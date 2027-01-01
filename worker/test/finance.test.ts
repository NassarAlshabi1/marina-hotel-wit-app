// ═══════════════════════════════════════════════════════════════
//  finance.test.ts — اختبارات نقاط /api/finance/*
//
//  يغطي: بوابة المصادقة، نموذج الـ13 أسبوعاً على بيانات مزروعة،
//  لوحة المؤشرات (16 صفاً)، بوابة الأدوار لل snapshots، دورة
//  الاعتماد ثم مقارنة «الفعلي مقابل المتوقع».
// ═══════════════════════════════════════════════════════════════

import { beforeEach, describe, expect, it } from 'vitest';
import { env, SELF } from 'cloudflare:test';
import { adminAuthHeader, resetDb, uniqueUuid } from './helpers';
import { loadFinanceInput } from '../src/finance-data';
import {
  analyzePaymentProfile,
  buildForecast,
  computeKpi,
  computeVariance,
  defaultForecastStart,
  hotelDayKeyOf,
  isCancelled,
  occupiesOnDay,
  parseDate,
  SCENARIOS,
  toDayKey,
  type BookingRow,
  type FinanceInput,
  type ForecastResult,
} from '../src/finance';

let admin = '';

beforeEach(async () => {
  await resetDb();
  admin = await adminAuthHeader();
});

// ─── أدوات الزرع المباشر في D1 ──────────────────────────────────

let counter = 0;
function nextUuid(prefix: string): string {
  counter += 1;
  return uniqueUuid(prefix) + counter;
}

function dayKey(d: Date): string {
  return d.toISOString().substring(0, 10);
}

async function seedRoom(n = 1): Promise<void> {
  for (let i = 0; i < n; i++) {
    await env.DB.prepare(
      `INSERT INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at)
       VALUES (?1, ?2, 'double', 15000, 'available', 1, 1)`
    )
      .bind(nextUuid('room'), `R${100 + i}-${counter}-${i}`)
      .run();
  }
}

async function seedBooking(o: {
  checkin: string;
  checkout: string;
  status?: string;
  due?: number;
  paid?: number;
  hotelDayCheckin?: string | null;
  hotelDayCheckout?: string | null;
}): Promise<string> {
  const bookingUuid = nextUuid('bk');
  await env.DB.prepare(
    `INSERT INTO bookings (local_uuid, room_number, guest_name, guest_phone,
        guest_nationality, checkin_date, checkout_date, status,
        hotel_day_checkin, hotel_day_checkout,
        calculated_nights, total_due_cached, total_paid_cached, created_at, updated_at)
     VALUES (?1, 'R100', 'ضيف اختبار', '777000000', 'يمني',
        ?2, ?3, ?4, ?7, ?8, 3, ?5, ?6, 1, 1)`
  )
    .bind(
      bookingUuid,
      o.checkin,
      o.checkout,
      o.status ?? 'مقيم',
      o.due ?? 120000,
      o.paid ?? 0,
      o.hotelDayCheckin ?? null,
      o.hotelDayCheckout ?? null
    )
    .run();
  return bookingUuid; // 0019: UUID link only, never numeric id
}

async function seedPayment(o: {
  bookingUuid?: string | null;
  amount: number;
  date: string;
  method?: string;
  revenueType?: string;
  hotelDayKey?: string | null;
}): Promise<void> {
  await env.DB.prepare(
    `INSERT INTO payments (local_uuid, booking_uuid_cache, amount, payment_date,
        hotel_day_key, payment_method, revenue_type, created_at, updated_at)
     VALUES (?1, ?2, ?3, ?4, ?7, ?5, ?6, 1, 1)`
  )
    .bind(
      nextUuid('pay'),
      o.bookingUuid ?? null,
      o.amount,
      o.date,
      o.method ?? 'نقدي',
      o.revenueType ?? 'room',
      o.hotelDayKey ?? null
    )
    .run();
}

async function seedExpense(o: {
  type: string;
  amount: number;
  date: string;
  hotelDayKey?: string | null;
}): Promise<void> {
  await env.DB.prepare(
    `INSERT INTO expenses (local_uuid, expense_type, description, amount, date, hotel_day_key, created_at, updated_at)
     VALUES (?1, ?2, 'اختبار', ?3, ?4, ?5, 1, 1)`
  )
    .bind(nextUuid('exp'), o.type, o.amount, o.date, o.hotelDayKey ?? null)
    .run();
}

async function seedEmployee(o: { salary: number; status: string }): Promise<void> {
  await env.DB.prepare(
    `INSERT INTO employees (local_uuid, name, basic_salary, status, created_at, updated_at)
     VALUES (?1, 'موظف اختبار', ?2, ?3, 1, 1)`
  )
    .bind(nextUuid('emp'), o.salary, o.status)
    .run();
}

// ─── الاختبارات ──────────────────────────────────────────────────

describe('GET /api/finance/* — auth gate', () => {
  it('rejects an unauthenticated request with 401', async () => {
    const res = await SELF.fetch('https://example.com/api/finance/forecast');
    expect(res.status).toBe(401);
  });
});

describe('GET /api/finance/forecast', () => {
  it('returns 13 weeks with zero flows on an empty database', async () => {
    const res = await SELF.fetch(
      'https://example.com/api/finance/forecast?scenario=base',
      { headers: { Authorization: admin } }
    );
    expect(res.status).toBe(200);
    const body = (await res.json()) as {
      source: string;
      scenario: { key: string };
      weeks: Array<Record<string, unknown>>;
      totalInflow: number;
      totalOutflow: number;
    };
    expect(body.source).toBe('d1');
    expect(body.scenario.key).toBe('base');
    expect(body.weeks.length).toBe(13);
    // بلا بيانات: خارج ثابت صفر (رواتب بلا موظفين نشطين)
    expect(body.totalInflow).toBe(0);
    expect(body.totalOutflow).toBe(0);
  });

  it('computes confirmed inflow from a current guest and history balance', async () => {
    await seedRoom(4);
    await seedEmployee({ salary: 400000, status: 'active' });

    // تاريخ يدفع رصيد البداية: +300000 نقد، -50000 مصروف
    await seedPayment({ bookingUuid: null, amount: 300000, date: '2026-07-01' });
    await seedExpense({ type: 'كهرباء', amount: 50000, date: '2026-07-02' });

    // نزيل حالي: دخل قبل بداية النموذج وبقية مستحقة
    const forecastStart = defaultForecastStart(new Date());
    const inPast = new Date(forecastStart.getTime() - 5 * 86_400_000);
    const after = new Date(forecastStart.getTime() + 5 * 86_400_000);
    const bk = await seedBooking({
      checkin: dayKey(inPast),
      checkout: dayKey(after),
      due: 200000,
      paid: 50000,
    });

    const res = await SELF.fetch(
      'https://example.com/api/finance/forecast?scenario=base',
      { headers: { Authorization: admin } }
    );
    expect(res.status).toBe(200);
    const body = (await res.json()) as {
      openingBalance: number;
      totalInflow: number;
      weeks: Array<{ inflow: { confirmed: number } }>;
    };
    // رصيد البداية = 300000 - 50000 = 250000
    expect(body.openingBalance).toBeCloseTo(250000, 0);
    // بقايا النزيل المؤكدة = 200000 - 50000 = 150000
    const confirmed = body.weeks.reduce((s, w) => s + w.inflow.confirmed, 0);
    expect(confirmed).toBeCloseTo(150000, 0);
    expect(bk.length).toBeGreaterThan(0);
  });

  it('honors custom scenario factors without lowering confirmed tier', async () => {
    await seedRoom(2);
    const forecastStart = defaultForecastStart(new Date());
    const inPast = new Date(forecastStart.getTime() - 2 * 86_400_000);
    // المغادرة داخل الأسبوع الأول/الثاني من النموذج (لا على حدّه)
    const after = new Date(forecastStart.getTime() + 9 * 86_400_000);
    await seedBooking({ checkin: dayKey(inPast), checkout: dayKey(after), due: 90000, paid: 0 });

    const res = await SELF.fetch(
      'https://example.com/api/finance/forecast?scenario=stress&revenue=0.5&collection=0.5',
      { headers: { Authorization: admin } }
    );
    expect(res.status).toBe(200);
    const body = (await res.json()) as {
      scenario: { key: string; revenueFactor: number };
      weeks: Array<{ inflow: { confirmed: number } }>;
    };
    expect(body.scenario.revenueFactor).toBe(0.5);
    // المؤكد لا يُخفض حتى في سيناريو الضغط
    const confirmed = body.weeks.reduce((s, w) => s + w.inflow.confirmed, 0);
    expect(confirmed).toBeCloseTo(90000, 0);
  });
});

describe('GET /api/finance/kpi', () => {
  it('returns 16 indicator rows with alert levels', async () => {
    await seedRoom(3);
    const today = new Date();
    const d = (offset: number) =>
      dayKey(new Date(Date.UTC(today.getUTCFullYear(), today.getUTCMonth(), today.getUTCDate() + offset)));
    await seedPayment({ amount: 100000, date: d(0), revenueType: 'room' });
    await seedExpense({ type: 'ديزل', amount: 20000, date: d(0) });

    const res = await SELF.fetch('https://example.com/api/finance/kpi', {
      headers: { Authorization: admin },
    });
    expect(res.status).toBe(200);
    const body = (await res.json()) as {
      source: string;
      rows: Array<{ label: string; status: string }>;
    };
    expect(body.source).toBe('d1');
    expect(body.rows.length).toBe(16);
    for (const row of body.rows) {
      expect(row.label.length).toBeGreaterThan(0);
      expect(['good', 'warning', 'danger', 'unknown']).toContain(row.status);
    }
  });
});

describe('finance snapshots — governance gate + approve flow', () => {
  it('blocks staff from listing and approving snapshots', async () => {
    // إنشاء موظف عادي عبر register محمي (يوجد admin مسبقاً → يتطلب admin)
    const staffRes = await SELF.fetch('https://example.com/api/auth/register', {
      method: 'POST',
      headers: { Authorization: admin, 'Content-Type': 'application/json' },
      body: JSON.stringify({ username: 'staff1', password: 'staff-pw-123', role: 'staff' }),
    });
    expect(staffRes.status).toBe(201);
    const staff = ((await staffRes.json()) as { token: string }).token;

    const listRes = await SELF.fetch('https://example.com/api/finance/snapshots', {
      headers: { Authorization: `Bearer ${staff}` },
    });
    expect(listRes.status).toBe(403);

    const postRes = await SELF.fetch('https://example.com/api/finance/snapshots', {
      method: 'POST',
      headers: { Authorization: `Bearer ${staff}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({}),
    });
    expect(postRes.status).toBe(403);
  });

  it('admin approves a snapshot then lists it', async () => {
    await seedRoom(2);
    const today = new Date();
    const start = dayKey(
      new Date(Date.UTC(today.getUTCFullYear(), today.getUTCMonth(), 1))
    );
    const res = await SELF.fetch('https://example.com/api/finance/snapshots', {
      method: 'POST',
      headers: { Authorization: admin, 'Content-Type': 'application/json' },
      body: JSON.stringify({ label: 'نسخة الاختبار', scenario: 'base', start }),
    });
    expect(res.status).toBe(201);
    const saved = (await res.json()) as { snapshot: { id: number; label: string } };
    expect(saved.snapshot.id).toBeGreaterThan(0);
    expect(saved.snapshot.label).toBe('نسخة الاختبار');

    const listRes = await SELF.fetch('https://example.com/api/finance/snapshots', {
      headers: { Authorization: admin },
    });
    expect(listRes.status).toBe(200);
    const list = (await listRes.json()) as {
      snapshots: Array<{ id: number; scenario_key: string }>;
    };
    expect(list.snapshots.some((s) => s.id === saved.snapshot.id)).toBe(true);
    return;
  });

  it('variance compares ended weeks against live actuals', async () => {
    await seedRoom(2);
    // نموذج بدأ قبل 3 أسابيع ⇒ أول أسبوعين منتهيان
    const today = new Date();
    const start = new Date(
      Date.UTC(today.getUTCFullYear(), today.getUTCMonth(), today.getUTCDate()) -
        21 * 86_400_000
    );
    const startKey = dayKey(start);

    // فعلي داخل الأسبوع الأول المنتهي
    const week1Mid = dayKey(new Date(start.getTime() + 3 * 86_400_000));
    await seedPayment({ amount: 70000, date: week1Mid, revenueType: 'room' });
    await seedExpense({ type: 'ديزل', amount: 10000, date: week1Mid });

    const approveRes = await SELF.fetch('https://example.com/api/finance/snapshots', {
      method: 'POST',
      headers: { Authorization: admin, 'Content-Type': 'application/json' },
      body: JSON.stringify({ label: 'أسبوع -3', scenario: 'base', start: startKey }),
    });
    expect(approveRes.status).toBe(201);
    const { snapshot } = (await approveRes.json()) as {
      snapshot: { id: number };
    };

    const varRes = await SELF.fetch(
      `https://example.com/api/finance/variance?snapshot_id=${snapshot.id}`,
      { headers: { Authorization: admin } }
    );
    expect(varRes.status).toBe(200);
    const body = (await varRes.json()) as {
      snapshotId: number;
      weeks: Array<{
        index: number;
        actual: { inflow: number; outflow: number } | null;
        status: string;
      }>;
    };
    expect(body.snapshotId).toBe(snapshot.id);
    // الأسبوعان المنتهيان لهما فعلي؛ البقية null
    const ended = body.weeks.filter((w) => w.actual != null);
    expect(ended.length).toBeGreaterThanOrEqual(2);
    expect(ended[0].actual!.inflow).toBeCloseTo(70000, 0);
    expect(ended[0].actual!.outflow).toBeCloseTo(10000, 0);
    for (const w of body.weeks) {
      expect(['green', 'yellow', 'red', 'unknown']).toContain(w.status);
    }
  });

  it('variance returns 404 for a missing snapshot', async () => {
    const res = await SELF.fetch(
      'https://example.com/api/finance/variance?snapshot_id=999999',
      { headers: { Authorization: admin } }
    );
    expect(res.status).toBe(404);
  });
});


// ✅ (2026-12-23) نافذة التحميل: صفوف قديمة لا تُقرأ، لكن مجاميع
// ما قبل النافذة تُبقي رصيد الافتتاح ورصيد الصندوق مطابقين
// لقراءة كل التاريخ — بما فيه دفعة فاسدة التاريخ (تدخل رصيد
// الصندوق الكلي وتخرج من رصيد الافتتاح المؤرخ كما كان دائماً).
describe('finance windowed load (pre-window aggregates)', () => {
  const dayOffset = (days: number) =>
    dayKey(new Date(Date.now() + days * 86_400_000));

  it('loader windows rows but carries exact pre-window totals', async () => {
    const oldBooking = await seedBooking({
      checkin: dayOffset(-800),
      checkout: dayOffset(-797),
      due: 90000,
      paid: 90000,
    });
    // إقامة طويلة بدأت قبل النافذة وما زالت قائمة — يجب أن تُحمَّل.
    const longStay = await seedBooking({
      checkin: dayOffset(-400),
      checkout: dayOffset(10),
      due: 500000,
      paid: 100000,
    });
    // حجز انتهى قبل النافذة لكن دفعة حديثة تشير إليه (تأخر تحصيل).
    const latePaid = await seedBooking({
      checkin: dayOffset(-300),
      checkout: dayOffset(-290),
      due: 60000,
      paid: 60000,
    });
    await seedPayment({ amount: 300000, date: dayOffset(-800) });
    await seedPayment({ amount: 7000, date: `${dayOffset(-800)}T25:00:00` });
    await seedPayment({ bookingUuid: latePaid, amount: 60000, date: dayOffset(-5) });
    await seedExpense({ type: 'كهرباء', amount: 50000, date: dayOffset(-799) });
    await seedExpense({ type: 'ديزل', amount: 20000, date: dayOffset(-1) });

    const input = await loadFinanceInput(env.DB, dayOffset(-90));
    // الصفوف: الحديثة فقط
    expect(input.payments.map((p) => p.amount)).toEqual([60000]);
    expect(input.expenses.map((e) => e.amount)).toEqual([20000]);
    // الحجوزات: الطويلة والمرجعية بدفعة حديثة، لا المنتهية القديمة
    const loaded = input.bookings.map((b) => b.booking_uuid);
    expect(loaded).toContain(longStay);
    expect(loaded).toContain(latePaid);
    expect(loaded).not.toContain(oldBooking);
    // المجاميع: الكلي يشمل الفاسد، والمؤرخ يستبعده
    expect(input.preWindowPaymentsTotal).toBe(307000);
    expect(input.preWindowPaymentsDatedTotal).toBe(300000);
    expect(input.preWindowExpensesTotal).toBe(50000);
    expect(input.preWindowExpensesDatedTotal).toBe(50000);
  });

  it('forecast opening and KPI cash balance keep full-history totals', async () => {
    await seedRoom(2);
    await seedPayment({ amount: 300000, date: dayOffset(-800) });
    await seedPayment({ amount: 7000, date: `${dayOffset(-800)}T25:00:00` });
    await seedExpense({ type: 'كهرباء', amount: 50000, date: dayOffset(-799) });

    const forecastRes = await SELF.fetch(
      'https://example.com/api/finance/forecast?scenario=base',
      { headers: { Authorization: admin } }
    );
    expect(forecastRes.status).toBe(200);
    const forecast = (await forecastRes.json()) as { openingBalance: number };
    // 300000 - 50000؛ الفاسدة التاريخ خارج الافتتاح المؤرخ
    expect(forecast.openingBalance).toBeCloseTo(250000, 0);

    const kpiRes = await SELF.fetch('https://example.com/api/finance/kpi', {
      headers: { Authorization: admin },
    });
    expect(kpiRes.status).toBe(200);
    const kpi = (await kpiRes.json()) as {
      rows: Array<{ label: string; currentText: string }>;
    };
    const balance = kpi.rows.find((r) => r.label === 'الرصيد آخر الأسبوع');
    // رصيد الصندوق الكلي: 300000 + 7000 - 50000
    expect(balance?.currentText).toBe('257,000');
  });
});

// ─── اليوم الفندقي 14:01 Asia/Aden (انحدار) ─────────────────────
//
// الإشغال والمال بمفاتيح فندقية لا تقويمية: كل يوم فندقي لمسه
// النزيل ليلة مباعة، ودفعة 01:00 بمفتاح سابق تبقى في فترته،
// و«الآن» يوم فندقي في عدن لا يوم UTC.

function hotelBooking(o: Partial<BookingRow>): BookingRow {
  return {
    booking_uuid: 'bk-hotel',
    checkin_date: '2026-01-01T14:01:00',
    checkout_date: '2026-01-03T14:01:00',
    actual_checkout: null,
    status: 'مقيم',
    calculated_nights: 3,
    total_due_cached: 300,
    total_paid_cached: 0,
    ...o,
  };
}

function hotelInput(o: Partial<FinanceInput>): FinanceInput {
  return {
    bookings: [],
    payments: [],
    expenses: [],
    employees: [],
    cashTransactions: [],
    totalRooms: 1,
    ...o,
  };
}

describe('hotel-day finance (14:01 Asia/Aden)', () => {
  it('counts 3 nights for 14:01 checkin to 14:01 checkout two days later (ADR)', () => {
    const b = hotelBooking({});
    const nights = [1, 2, 3, 4].filter((d) =>
      occupiesOnDay(b, new Date(Date.UTC(2026, 0, d)))
    ).length;
    expect(nights).toBe(3);

    // ADR: إيراد 300 على 3 ليالٍ مباعة = 100 (لا 150 على ليلتين).
    const profile = analyzePaymentProfile(
      hotelInput({
        bookings: [b],
        payments: [{
          booking_uuid_cache: 'bk-hotel', amount: 300,
          payment_date: '2026-01-02T15:00:00',
          payment_method: 'نقدي', revenue_type: 'room',
        }],
      }),
      new Date('2026-01-03T12:00:00Z'), // 15:00 عدن — اليوم الفندقي 3 يناير
      90,
      3
    );
    expect(profile.historicalOccupancy).toBe(1);
    expect(profile.historicalAdr).toBe(100);
  });

  it('counts one night for same-day 15:00 to 20:00, not zero', () => {
    const b = hotelBooking({
      checkin_date: '2026-01-01T15:00:00',
      checkout_date: '2026-01-01T20:00:00',
      calculated_nights: 1,
    });
    expect(occupiesOnDay(b, new Date(Date.UTC(2026, 0, 1)))).toBe(true);
    expect(occupiesOnDay(b, new Date(Date.UTC(2026, 0, 2)))).toBe(false);
  });

  it('keeps a 01:00 payment/expense/cash entry in its previous hotel day (KPI)', () => {
    // الآن: 15:00 عدن 7 يناير — الفترة الحالية تنتهي باليوم
    // الفندقي 7 يناير، وقيود 01:00 من 8 يناير بمفتاح 7 يناير
    // داخلها لا مستبعدة ولا منقولة لليوم التقويمي 8.
    const kpi = computeKpi(
      hotelInput({
        payments: [{
          booking_uuid_cache: null, amount: 50000,
          payment_date: '2026-01-08T01:00:00', hotel_day_key: '2026-01-07',
          payment_method: 'نقدي', revenue_type: 'room',
        }],
        expenses: [{
          expense_type: 'ديزل', amount: 10000,
          date: '2026-01-08T01:00:00', hotel_day_key: '2026-01-07',
        }],
        cashTransactions: [{
          transaction_type: 'income', amount: 50000,
          transaction_time: '2026-01-08T01:00:00', // بلا مفتاح: اشتقاق 14:01
        }],
      }),
      new Date('2026-01-07T12:00:00Z'),
      null
    );
    const row = (label: string) => kpi.rows.find((r) => r.label === label);
    expect(row('النقد المحصل')?.currentText).toBe('50,000');
    expect(row('إجمالي المصروفات')?.currentText).toBe('10,000');
    expect(row('فرق الصندوق')?.currentText).toBe('0');
  });

  it('treats 01:00 money with a previous hotel key as opening balance', () => {
    const forecast = buildForecast(
      hotelInput({
        payments: [{
          booking_uuid_cache: null, amount: 1000,
          payment_date: '2026-01-08T01:00:00', hotel_day_key: '2026-01-07',
          payment_method: 'نقدي', revenue_type: 'room',
        }],
        expenses: [{
          expense_type: 'ديزل', amount: 400,
          date: '2026-01-08T01:00:00', hotel_day_key: '2026-01-07',
        }],
      }),
      SCENARIOS.base,
      { methods: [{ method: 'نقدي', share: 1, lagDays: 0, sampleCount: 0 }],
        historicalOccupancy: 0, historicalAdr: 0, sampleDays: 30 },
      new Date('2026-01-07T12:00:00Z'),
      { forecastStart: new Date(Date.UTC(2026, 0, 8)), weeksCount: 1 }
    );
    expect(forecast.openingBalance).toBe(600);
  });

  it('buckets variance actuals by hotel day, not calendar day', () => {
    const snapshot = {
      weeks: [{
        index: 1, start: '2026-01-01', end: '2026-01-07',
        inflow: { confirmed: 0, probable: 0, estimated: 0 },
        outflow: { salaries: 0, diesel: 0, utilities: 0, maintenance: 0, other: 0 },
      }],
    } as unknown as ForecastResult;
    const variance = computeVariance(
      1, 'اختبار', '2026-01-01T00:00:00Z', snapshot,
      hotelInput({
        payments: [{
          booking_uuid_cache: null, amount: 7000,
          payment_date: '2026-01-08T01:00:00', hotel_day_key: '2026-01-07',
          payment_method: 'نقدي', revenue_type: 'room',
        }],
        expenses: [{
          expense_type: 'ديزل', amount: 2000,
          date: '2026-01-08T01:00:00', hotel_day_key: '2026-01-07',
        }],
      }),
      new Date('2026-01-09T12:00:00Z')
    );
    expect(variance.weeks).toHaveLength(1);
    expect(variance.weeks[0].actual).toEqual({ inflow: 7000, outflow: 2000, netFlow: 5000 });
  });

  it('derives hotel keys across Z/offsets and single-digit hours', () => {
    // 10:00Z = 13:00 عدن قبل 14:01 — اليوم الفندقي السابق.
    expect(hotelDayKeyOf('2026-05-19T10:00:00Z')).toBe('2026-05-18');
    expect(hotelDayKeyOf('2026-05-19T11:01:00Z')).toBe('2026-05-19');
    expect(hotelDayKeyOf('2026-05-19T16:01:00+05:00')).toBe('2026-05-19');
    expect(hotelDayKeyOf('2026-05-19T08:00:00-03:00')).toBe('2026-05-18');
    // ساعة أحادية: 9:00 جدارية عدن قبل الحدّ — لا انحراف نصي.
    expect(hotelDayKeyOf('2026-05-19 9:00')).toBe('2026-05-18');
    // المفتاح الصريح الصالح يحسم، والفاسد يُتجاهل للاشتقاق.
    expect(hotelDayKeyOf('2026-05-19T20:00:00', '2026-05-17')).toBe('2026-05-17');
    expect(hotelDayKeyOf('2026-05-19T20:00:00', '2100-02-29')).toBe('2026-05-19');
  });

  it('rejects impossible dates in parseDate instead of rolling over', () => {
    expect(parseDate('2100-02-29')).toBeNull(); // 2100 ليست كبيسة
    expect(parseDate('2026-02-30')).toBeNull();
    expect(parseDate('2026-13-01')).toBeNull();
    expect(parseDate('2026-01-01T25:00:00')).toBeNull();
    expect(toDayKey(parseDate('2000-02-29')!)).toBe('2000-02-29');
  });

  it('recognizes both Arabic cancelled spellings', () => {
    expect(isCancelled('ملغى')).toBe(true);
    expect(isCancelled('ملغي')).toBe(true);
    expect(isCancelled('مقيم')).toBe(false);
    // وملغى مستبعد من الإشغال فعلاً لا من الدالة فقط.
    const profile = analyzePaymentProfile(
      hotelInput({ bookings: [hotelBooking({ status: 'ملغى' })] }),
      new Date('2026-01-03T12:00:00Z'),
      90,
      3
    );
    expect(profile.historicalOccupancy).toBe(0);
  });

  it('uses the Aden hotel day for "now", not the UTC date', () => {
    // 00:30Z أول فبراير = 03:30 عدن — اليوم الفندقي ما يزال
    // 31 يناير، فبداية النموذج 1 فبراير لا 1 مارس (حساب UTC).
    expect(toDayKey(defaultForecastStart(new Date('2026-02-01T00:30:00Z'))))
      .toBe('2026-02-01');
    // فترة KPI تنتهي باليوم الفندقي 7 يناير رغم أن عدن 8 يناير
    // 01:30 (22:30Z من 7 يناير).
    const kpi = computeKpi(
      hotelInput({
        payments: [{
          booking_uuid_cache: null, amount: 9000,
          payment_date: '2026-01-07T15:00:00',
          payment_method: 'نقدي', revenue_type: 'room',
        }],
      }),
      new Date('2026-01-07T22:30:00Z'),
      null
    );
    expect(kpi.currentPeriodText).toContain('7/1');
    expect(kpi.rows.find((r) => r.label === 'النقد المحصل')?.currentText).toBe('9,000');
  });

  it('loader passes hotel_day_* through and windows by hotel key', async () => {
    const bk = await seedBooking({
      checkin: '2026-01-08T01:00:00', checkout: '2026-01-10T12:00:00',
      hotelDayCheckin: '2026-01-07', hotelDayCheckout: '2026-01-09',
    });
    // دفعة 01:00 بمفتاح فندقي سابق: نافذة تبدأ بمفتاحها تُحمّلها.
    await seedPayment({
      bookingUuid: bk, amount: 50000, date: '2026-01-08T01:00:00',
      hotelDayKey: '2026-01-07',
    });
    await seedExpense({
      type: 'ديزل', amount: 10000, date: '2026-01-08T01:00:00',
      hotelDayKey: '2026-01-07',
    });

    const input = await loadFinanceInput(env.DB, '2026-01-07');
    expect(input.payments).toHaveLength(1);
    expect(input.payments[0].hotel_day_key).toBe('2026-01-07');
    expect(input.expenses).toHaveLength(1);
    expect(input.expenses[0].hotel_day_key).toBe('2026-01-07');
    const loaded = input.bookings.find((b) => b.booking_uuid === bk);
    expect(loaded?.hotel_day_checkin).toBe('2026-01-07');
    expect(loaded?.hotel_day_checkout).toBe('2026-01-09');
    // ولا تُحسب ما قبل النافذة في المجاميع.
    expect(input.preWindowPaymentsTotal).toBe(0);
    expect(input.preWindowExpensesTotal).toBe(0);
  });
});
