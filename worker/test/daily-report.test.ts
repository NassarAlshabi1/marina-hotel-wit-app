// ═══════════════════════════════════════════════════════════════
//  daily-report.test.ts — تقرير اليوم الفندقي الشامل
//
//  يغطي buildDailyReport/formatDailyReportText مباشرة ومسار
//  AI ‏daily_summary الذي يستعملهما: يوم فندقي (hotel_day_key مع
//  fallback تاريخ القيد)، دفعة محسوبة فقط في الإيراد، رواتب
//  نقدية منفصلة عن الخصومات غير النقدية، أرصدة/ديون، تنبيهات،
//  ريالات كاملة وأرقام إنجليزية. لا إرسال Telegram في الـWorker.
// ═══════════════════════════════════════════════════════════════

import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { handleAiRequest, type AiBinding } from '../src/ai';
import { buildDailyReport, formatDailyReportText, hotelDayKeyAden } from '../src/daily-report';
import { resetDb, uniqueUuid } from './helpers';

beforeEach(async () => {
  await resetDb();
});

const DAY = '2026-12-24';
const NEXT = '2026-12-25';

async function seedRoom(number: string, status: string): Promise<void> {
  await env.DB.prepare(
    `INSERT INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at, last_modified)
     VALUES (?,?, 'double', 10000, ?, 1700000000, 1700000000, 0)`,
  ).bind(uniqueUuid('r'), number, status).run();
}

async function seedBooking(opts: {
  room: string; status: string; checkin: string; checkout?: string | null;
  actualCheckout?: string | null; remaining?: number; hotelDayCheckin?: string | null;
}): Promise<void> {
  await env.DB.prepare(
    `INSERT INTO bookings (local_uuid, room_number, guest_name, guest_phone, guest_nationality,
       checkin_date, checkout_date, actual_checkout, status, hotel_day_checkin,
       remaining_balance_cached, created_at, updated_at, last_modified)
     VALUES (?,?, 'نزيل', '777000', 'يمني', ?, ?, ?, ?, ?, ?, 1700000000, 1700000000, 0)`,
  ).bind(
    uniqueUuid('b'), opts.room, opts.checkin, opts.checkout ?? null,
    opts.actualCheckout ?? null, opts.status, opts.hotelDayCheckin ?? null,
    opts.remaining ?? 0,
  ).run();
}

async function seedPayment(opts: {
  amount: number; date: string; hotelDayKey?: string | null;
  voided?: boolean; pending?: boolean;
}): Promise<void> {
  await env.DB.prepare(
    `INSERT INTO payments (local_uuid, amount, payment_date, payment_method, revenue_type,
       hotel_day_key, is_voided, is_pending_balance, created_at, updated_at, last_modified)
     VALUES (?,?,?, 'نقدي', 'room', ?, ?, ?, 1700000000, 1700000000, 0)`,
  ).bind(
    uniqueUuid('p'), opts.amount, opts.date, opts.hotelDayKey ?? null,
    opts.voided ? 1 : 0, opts.pending ? 1 : 0,
  ).run();
}

async function seedExpense(opts: {
  type: string; amount: number; date: string; hotelDayKey?: string | null;
  kind?: string | null; description?: string; auto?: boolean;
}): Promise<void> {
  await env.DB.prepare(
    `INSERT INTO expenses (local_uuid, expense_type, expense_kind, description, amount, date,
       hotel_day_key, is_auto_generated, created_at, updated_at, last_modified)
     VALUES (?,?,?,?,?,?,?,?, 1700000000, 1700000000, 0)`,
  ).bind(
    uniqueUuid('e'), opts.type, opts.kind ?? null, opts.description ?? 'بند',
    opts.amount, opts.date, opts.hotelDayKey ?? null, opts.auto ? 1 : 0,
  ).run();
}

async function seedDebt(remaining: number, settled = false): Promise<void> {
  await env.DB.prepare(
    `INSERT INTO debts (local_uuid, guest_name, checkin_date, checkout_date, total_amount,
       paid_amount, remaining_amount, payment_date, is_settled, created_at, updated_at, last_modified)
     VALUES (?, 'مدين', ?, ?, ?, 0, ?, ?, ?, 1700000000, 1700000000, 0)`,
  ).bind(uniqueUuid('d'), DAY, DAY, remaining, remaining, DAY, settled ? 1 : 0).run();
}

async function seedScenario(): Promise<void> {
  await seedRoom('101', 'محجوزة');
  await seedRoom('102', 'محجوزة');
  await seedRoom('103', 'شاغرة');
  await seedRoom('104', 'صيانة');
  // وصول في اليوم الفندقي (hotel_day_checkin يحسم رغم تاريخ دخول أبكر)
  await seedBooking({ room: '101', status: 'محجوزة', checkin: '2026-12-23T20:00:00', checkout: NEXT, hotelDayCheckin: DAY, remaining: 30000 });
  // متأخر عن المغادرة + رصيد دائن
  await seedBooking({ room: '102', status: 'محجوزة', checkin: '2026-12-20', checkout: '2026-12-23', remaining: -5000 });
  // مغادرة فعلية في المدى
  await seedBooking({ room: '103', status: 'مكتمل', checkin: '2026-12-22', checkout: DAY, actualCheckout: `${NEXT}T12:00:00` });
  // ملغي لا يُحسب وصولاً
  await seedBooking({ room: '104', status: 'ملغي', checkin: DAY, checkout: NEXT });

  await seedPayment({ amount: 50000, date: `${DAY}T10:00:00`, hotelDayKey: DAY });
  // بلا hotel_day_key: fallback تاريخ الدفعة
  await seedPayment({ amount: 20000, date: `${DAY}T23:30:00` });
  // تاريخ تقويمي لاحق لكن يوم فندقي = DAY (قبل القطع) فيُحسب
  await seedPayment({ amount: 10000, date: `${NEXT}T01:00:00`, hotelDayKey: DAY });
  await seedPayment({ amount: 7000, date: DAY, hotelDayKey: DAY, voided: true });
  await seedPayment({ amount: 3000, date: DAY, hotelDayKey: DAY, pending: true });
  await seedPayment({ amount: 99999, date: NEXT, hotelDayKey: NEXT }); // خارج المدى

  await seedExpense({ type: 'ديزل', amount: 15000, date: DAY, hotelDayKey: DAY });
  await seedExpense({ type: 'سحب راتب', amount: 10000, date: DAY }); // legacy بلا kind
  await seedExpense({ type: 'سلفة', amount: 5000, date: DAY, kind: 'salary_advance' });
  await seedExpense({ type: 'خصم راتب', amount: 2000, date: DAY }); // غير نقدي
  await seedExpense({ type: 'خصم من الراتب', amount: 1000, date: DAY, auto: true, description: 'قسط سلفة شهرية' }); // غير نقدي
  await seedExpense({ type: 'ديزل', amount: 88888, date: NEXT, hotelDayKey: NEXT }); // خارج المدى

  await seedDebt(12000);
  await seedDebt(4000, true); // مسدد — خارج
}

describe('daily report aggregation', () => {
  it('aggregates rooms, movement, hotel-day finance, balances and alerts', async () => {
    await seedScenario();
    const report = await buildDailyReport(env.DB, DAY, DAY);

    expect(report.rooms).toMatchObject({
      total: 4, occupied: 2, available: 1, maintenance: 1, occupancyPct: 50, activeBookings: 2,
    });
    expect(report.movement).toEqual({
      arrivals: 1, departuresActual: 1, departuresScheduled: 0,
    });
    expect(report.finance).toMatchObject({
      revenue: 80000, revenueCount: 3,
      voidedAmount: 7000, voidedCount: 1,
      pendingAmount: 3000, pendingCount: 1,
      expensesCash: 30000, expensesCashCount: 3,
      salaryCash: 15000, salaryCashCount: 2,
      operatingExpenses: 15000,
      nonCashDeductions: 3000, nonCashCount: 2,
      net: 50000,
    });
    expect(report.balances).toMatchObject({
      remainingBalance: 30000, bookingsWithBalance: 1, creditBalance: 5000,
      unsettledDebts: 12000, unsettledDebtsCount: 1,
    });
    expect(report.alerts.join('\n')).toContain('متأخرة');
    expect(report.alerts.join('\n')).toContain('الصيانة');
    expect(report.alerts.join('\n')).toContain('مبطلة');
    expect(report.alerts.join('\n')).toContain('معلّقة');
  });

  it('formats all sections with English numerals and whole riyals', async () => {
    await seedScenario();
    const text = formatDailyReportText(await buildDailyReport(env.DB, DAY, DAY));
    for (const section of ['الملخص التنفيذي', 'الغرف والإشغال', 'الحركة', 'المالي باليوم الفندقي', 'الأرصدة والديون', 'التنبيهات']) {
      expect(text).toContain(section);
    }
    expect(text).toContain('80,000');
    expect(text).toContain('50,000');
    expect(text).not.toMatch(/[٠-٩]/); // لا أرقام عربية مشرقية
    expect(text).not.toMatch(/\d+\.\d/); // لا كسور عشرية
  });

  it('empty day reports zeros and no alerts', async () => {
    const report = await buildDailyReport(env.DB, DAY, DAY);
    expect(report.finance.net).toBe(0);
    expect(report.rooms.total).toBe(0);
    expect(report.alerts).toEqual([]);
    expect(formatDailyReportText(report)).toContain('لا تنبيهات');
  });
});

describe('ai daily_summary path', () => {
  function mockAi(plan: unknown): AiBinding {
    return { async run() { return { response: JSON.stringify(plan) }; } };
  }

  it('returns the comprehensive report as answer plus a flat row', async () => {
    await seedScenario();
    const res = await handleAiRequest(
      new Request('https://example.com/api/ai/query', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ prompt: 'تقرير اليوم' }),
      }),
      {
        DB: env.DB,
        AI: mockAi({ kind: 'query', queryType: 'daily_summary', dateFrom: DAY, dateTo: DAY, explanation: 'x' }),
      },
      'employee',
    );
    expect(res.status).toBe(200);
    const body = (await res.json()) as {
      answer: string;
      rows: Array<Record<string, number | string>>;
    };
    expect(body.answer).toContain('الملخص التنفيذي');
    expect(body.rows).toHaveLength(1);
    expect(body.rows[0]).toMatchObject({
      hotel_day_from: DAY, hotel_day_to: DAY,
      revenue: 80000, expenses_cash: 30000, salary_cash: 15000, net: 50000,
      occupied_rooms: 2, arrivals: 1, unsettled_debts: 12000,
    });
  });
});

describe('hotel day boundary 14:01 Asia/Aden', () => {
  it('hotelDayKeyAden with injected instants on both sides', () => {
    // عدن UTC+3: 01:00 عدن = 22:00Z من اليوم السابق.
    expect(hotelDayKeyAden(Date.parse('2026-12-24T22:00:00Z'))).toBe('2026-12-24');
    // 14:00 عدن قبل الحد بدقيقة → اليوم الفندقي السابق.
    expect(hotelDayKeyAden(Date.parse('2026-12-25T11:00:00Z'))).toBe('2026-12-24');
    // 14:01 عدن = بداية اليوم الفندقي الجديد.
    expect(hotelDayKeyAden(Date.parse('2026-12-25T11:01:00Z'))).toBe('2026-12-25');
    expect(hotelDayKeyAden(Date.parse('2026-12-25T20:59:00Z'))).toBe('2026-12-25');
  });

  it('derives hotel day from recording time when key is absent', async () => {
    // دفعة 01:00 بعد منتصف الليل بلا مفتاح: يومها الفندقي DAY لا NEXT.
    await seedPayment({ amount: 11000, date: `${NEXT}T01:00:00` });
    // 14:00 بلا مفتاح: قبل الحد بدقيقة → اليوم السابق.
    await seedPayment({ amount: 22000, date: `${NEXT} 14:00:00` });
    // 14:01 بلا مفتاح: اليوم الجديد.
    await seedPayment({ amount: 33000, date: `${NEXT}T14:01:00` });
    // تاريخ وحده بلا وقت: يومه كما هو.
    await seedExpense({ type: 'ديزل', amount: 4400, date: DAY });
    // مصروف 01:00 بلا مفتاح ينتمي لليوم السابق.
    await seedExpense({ type: 'ديزل', amount: 5500, date: `${DAY}T01:00:00` });

    const dayReport = await buildDailyReport(env.DB, DAY, DAY);
    expect(dayReport.finance.revenue).toBe(33000);
    expect(dayReport.finance.operatingExpenses).toBe(4400);
    const nextReport = await buildDailyReport(env.DB, NEXT, NEXT);
    expect(nextReport.finance.revenue).toBe(33000);
  });

  // قفل الانحدار لبند P1 رقم 6 في «تقرير-تشخيص-اليوم-الفندقي.md»: المغادرات
  // والمتأخرات كانت تُقارن ببادئة `substr(...,1,10)` التقويمية الخام، فكانت
  // مغادرة 01: عدن تُحسب في تقرير اليوم الفندقي التالي خطأً. الآن عبر
  // hotelDayExpr فقط (التوقيت الفعلي، لا المفتاح) وhotel_day_checkout.
  it('buckets departures and overdue by hotel checkout day, not calendar prefix', async () => {
    await seedRoom('101', 'محجوزة');
    await seedRoom('102', 'محجوزة');
    await seedRoom('103', 'محجوزة');
    await seedRoom('104', 'محجوزة');
    // مغادرة فعلية 01:00 عدن من NEXT: قبل الحدّ → اليوم الفندقي DAY.
    await seedBooking({ room: '101', status: 'مكتمل', checkin: '2026-12-22', checkout: NEXT, actualCheckout: `${NEXT}T01:00:00` });
    // مغادرة فعلية 14:01 عدن من NEXT: بعد الحدّ → NEXT.
    await seedBooking({ room: '102', status: 'مكتمل', checkin: '2026-12-22', checkout: NEXT, actualCheckout: `${NEXT} 14:01:00` });
    // مغادرة مجدولة 01:00 عدن من NEXT (نشط بلا مغادرة فعلية): اليوم الفندقي DAY.
    await seedBooking({ room: '103', status: 'محجوزة', checkin: '2026-12-22', checkout: `${NEXT}T01:00:00` });
    // مغادرة مجدولة 14:01 عدن من NEXT: NEXT.
    await seedBooking({ room: '104', status: 'محجوزة', checkin: '2026-12-22', checkout: `${NEXT} 14:01:00` });

    const dayReport = await buildDailyReport(env.DB, DAY, DAY);
    expect(dayReport.movement).toEqual({ arrivals: 0, departuresActual: 1, departuresScheduled: 1 });

    const nextReport = await buildDailyReport(env.DB, NEXT, NEXT);
    expect(nextReport.movement).toEqual({ arrivals: 0, departuresActual: 1, departuresScheduled: 1 });
    // 103 فقط: يوم مغادرتها الفندقي DAY < NEXT وما زالت نشطة بلا مغادرة فعلية.
    // 104 يوم مغادرتها الفندقي NEXT فليست متأخرة بعد.
    expect(nextReport.alerts.join('\n')).toContain('حجوزات متأخرة عن المغادرة: 1');
  });
});

describe('hotelDayExpr offsets and single-digit hour (regression)', () => {
  it('converts Z/+/- offsets to Aden before the 14:01 boundary', async () => {
    // 10:00Z = 13:00 عدن قبل الحدّ — اليوم الفندقي 18 مايو.
    await seedPayment({ amount: 1000, date: '2026-05-19T10:00:00Z' });
    // 11:01Z = 14:01 عدن — بداية اليوم الفندقي 19 مايو.
    await seedPayment({ amount: 2000, date: '2026-05-19T11:01:00Z' });
    // 16:01+05:00 = 11:01Z = 14:01 عدن — 19 مايو.
    await seedPayment({ amount: 4000, date: '2026-05-19T16:01:00+05:00' });
    // 08:00-03:00 = 11:00Z = 14:00 عدن قبل الحدّ بدقيقة — 18 مايو.
    await seedPayment({ amount: 8000, date: '2026-05-19T08:00:00-03:00' });

    const may18 = await buildDailyReport(env.DB, '2026-05-18', '2026-05-18');
    expect(may18.finance.revenue).toBe(9000);
    const may19 = await buildDailyReport(env.DB, '2026-05-19', '2026-05-19');
    expect(may19.finance.revenue).toBe(6000);
  });

  it('reads a single-digit hour as 09:00 without drifting', async () => {
    // 9:00 جدارية عدن قبل 14:01 — اليوم الفندقي السابق، لا
    // انحراف مقارنة نصية ('9:00' > '14:01' حرفياً).
    await seedPayment({ amount: 1100, date: '2026-05-19 9:00' });
    await seedExpense({ type: 'ديزل', amount: 2200, date: '2026-05-19T9:05:00' });

    const may18 = await buildDailyReport(env.DB, '2026-05-18', '2026-05-18');
    expect(may18.finance.revenue).toBe(1100);
    expect(may18.finance.operatingExpenses).toBe(2200);
    const may19 = await buildDailyReport(env.DB, '2026-05-19', '2026-05-19');
    expect(may19.finance.revenue).toBe(0);
    expect(may19.finance.operatingExpenses).toBe(0);
  });

  it('excludes both Arabic cancelled spellings from arrivals', async () => {
    await seedBooking({ room: '201', status: 'ملغى', checkin: DAY, checkout: NEXT });
    await seedBooking({ room: '202', status: 'ملغي', checkin: DAY, checkout: NEXT });
    const report = await buildDailyReport(env.DB, DAY, DAY);
    expect(report.movement.arrivals).toBe(0);
  });
});
