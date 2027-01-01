// ═══════════════════════════════════════════════════════════════
//  sync.nights-validation.test.ts — تحقق الليالي والتواريخ عند
//  حدود sync push (2027-01-01)
//
//  الانحدار المحروس: مفاتيح hotel_day*/تواريخ بأرقام عربية
//  (٢٠٢٦-٠١-٠١) أو صيغة فاسدة كانت تُقبل وتُخزَّن ثم تختفي من
//  التقارير (مقارنات نصية BETWEEN/substr)، وcalculated_nights
//  العبثي (999/"abc"/سالب) وأسعار الليالي السالبة كانت تمرّ.
//  الآن: رفض validation_error صريح قبل أي كتابة، وحد ليالٍ
//  موثق 0..366 (سنة كبيسة)، وطبقة D1 ثانية: CHECK في schema.sql
//  ومشغّلات migration 0022 للقاعدة القائمة دون مسّ بياناتها.
// ═══════════════════════════════════════════════════════════════

import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { classifyPushError, validatePushNightsAndDates } from '../src/database';
import migration0022 from '../migrations/0022_nights_dates_validation.sql?raw';
import {
  resetDb,
  adminAuthHeader,
  paymentPayload,
  pushOp,
  pushOperations,
  uniqueUuid,
  type PushResponseBody,
} from './helpers';

const NIGHT_BOOKING_UUID = '00000000-0000-4000-8000-000000009101';
const PRICE_ROOM_UUID = '00000000-0000-4000-8000-000000009102';

beforeEach(async () => {
  await resetDb();
  // حجز/غرفة هدفا روابط الليالي وتعديل السعر (عقد الروابط الجديد).
  await env.DB.prepare(
    `INSERT INTO bookings (local_uuid, room_number, guest_name, guest_phone,
       guest_nationality, checkin_date, checkout_date, status,
       created_at, updated_at, last_modified, version, vector_clock, device_id)
     VALUES (?, '101', 'نزيل', '777', 'يمني', '2026-01-01', '2026-01-03',
       'محجوزة', 1700000000, 1700000000, 1700000000, 1, '{}', 'device-A')`
  )
    .bind(NIGHT_BOOKING_UUID)
    .run();
  await env.DB.prepare(
    `INSERT INTO rooms (local_uuid, room_number, type, price, status,
       created_at, updated_at, last_modified, version, vector_clock, device_id)
     VALUES (?, '102', 'double', 40000, 'available',
       1700000000, 1700000000, 1700000000, 1, '{}', 'device-A')`
  )
    .bind(PRICE_ROOM_UUID)
    .run();
});

async function push(auth: string, ops: unknown[]): Promise<PushResponseBody> {
  const res = await pushOperations(auth, ops);
  expect(res.status).toBe(200);
  return (await res.json()) as PushResponseBody;
}

async function rowOf(
  table: string,
  localUuid: string
): Promise<Record<string, unknown> | null> {
  return env.DB.prepare(`SELECT * FROM ${table} WHERE local_uuid = ?`)
    .bind(localUuid)
    .first<Record<string, unknown>>();
}

const base = {
  created_at: 1700000000,
  updated_at: 1700000000,
  last_modified: 1700000000,
  version: 1,
  origin: 'local',
  vector_clock: '{}',
  device_id: 'device-A',
};

function bookingPayload(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    ...base,
    local_uuid: uniqueUuid('booking'),
    room_number: '101',
    guest_name: 'نزيل',
    guest_phone: '777000',
    guest_nationality: 'يمني',
    checkin_date: '2026-01-01',
    checkout_date: '2026-01-03',
    status: 'محجوزة',
    expected_nights: 2,
    calculated_nights: 2,
    total_nights_cached: 2,
    hotel_day_checkin: '2026-01-01',
    hotel_day_checkout: '2026-01-03',
    ...overrides,
  };
}

function nightPayload(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    ...base,
    local_uuid: uniqueUuid('night'),
    booking_local_id: 1,
    booking_uuid_cache: NIGHT_BOOKING_UUID,
    hotel_day_key: '2026-01-01',
    night_start: '2026-01-01',
    night_end: '2026-01-02',
    nightly_rate: 50000,
    base_rate: 50000,
    adjustment: 0,
    final_rate: 50000,
    sequence: 0,
    ...overrides,
  };
}

describe('nights/dates validation: Arabic-Indic and malformed dates', () => {
  it.each([
    ['hotel_day_checkin Arabic digits', { hotel_day_checkin: '٢٠٢٦-٠١-٠١' }],
    ['hotel_day_checkout Arabic digits', { hotel_day_checkout: '٢٠٢٦-٠١-٠٣' }],
    ['checkin_date Arabic digits', { checkin_date: '٢٠٢٦-٠١-٠١' }],
    ['checkout_date slash format', { checkout_date: '03/01/2026' }],
    ['checkin_date impossible month', { checkin_date: '2026-13-01' }],
    ['checkin_date impossible day', { checkin_date: '2026-02-30' }],
    ['checkin_date garbage', { checkin_date: 'not-a-date' }],
    ['checkin_date empty', { checkin_date: '' }],
    ['actual_checkout Arabic digits', { actual_checkout: '٢٠٢٦-٠١-٠٣' }],
  ])('rejects booking with %s explicitly and writes nothing', async (_label, overrides) => {
    const auth = await adminAuthHeader();
    const payload = bookingPayload(overrides);
    const body = await push(auth, [pushOp('bookings', 'create', payload)]);
    expect(body.summary.success).toBe(0);
    expect(body.summary.failed).toBe(1);
    expect(body.results[0].status).toBe('validation_error');
    expect(body.results[0].error).toContain('bookings.');
    expect(await rowOf('bookings', payload.local_uuid as string)).toBeNull();
  });

  it.each([
    ['payment_date Arabic digits', { payment_date: '٢٠٢٦-٠١-٠١' }],
    ['hotel_day_key Arabic digits', { hotel_day_key: '٢٠٢٦-٠١-٠١' }],
    ['hotel_day_key datetime not a day key', { hotel_day_key: '2026-01-01T10:00:00' }],
    ['payment_date empty', { payment_date: '' }],
  ])('rejects payment with %s', async (_label, overrides) => {
    const auth = await adminAuthHeader();
    const payload = paymentPayload(overrides);
    const body = await push(auth, [pushOp('payments', 'create', payload)]);
    expect(body.summary.failed).toBe(1);
    expect(body.results[0].status).toBe('validation_error');
    expect(await rowOf('payments', payload.local_uuid as string)).toBeNull();
  });

  it.each([
    ['hotel_day_key Arabic digits', { hotel_day_key: '٢٠٢٦-٠١-٠١' }],
    ['hotel_day_key empty (identity key)', { hotel_day_key: '' }],
    ['night_start Arabic digits', { night_start: '٢٠٢٦-٠١-٠١' }],
    ['night_end malformed', { night_end: '2026/01/02' }],
  ])('rejects booking_night with %s', async (_label, overrides) => {
    const auth = await adminAuthHeader();
    const payload = nightPayload(overrides);
    const body = await push(auth, [pushOp('booking_nights', 'create', payload)]);
    expect(body.summary.failed).toBe(1);
    expect(body.results[0].status).toBe('validation_error');
    expect(await rowOf('booking_nights', payload.local_uuid as string)).toBeNull();
  });

  it('rejects Arabic/empty hotel_day_ledger key (row identity)', async () => {
    const auth = await adminAuthHeader();
    for (const key of ['٢٠٢٦-٠١-٠١', '']) {
      const payload = { ...base, local_uuid: uniqueUuid('ledger'), hotel_day_key: key, total_income: 100 };
      const body = await push(auth, [pushOp('hotel_day_ledger', 'create', payload)]);
      expect(body.summary.failed).toBe(1);
      expect(body.results[0].status).toBe('validation_error');
      expect(await rowOf('hotel_day_ledger', payload.local_uuid)).toBeNull();
    }
  });

  it('validates hotel_day* generically on other entities (unit)', () => {
    expect(
      validatePushNightsAndDates('expenses', 'create', { hotel_day_key: '٢٠٢٦-٠١-٠١' })
    ).toContain('expenses.hotel_day_key');
    expect(
      validatePushNightsAndDates('salary_cycles', 'create', { hotel_day_start: '2026-1-1' })
    ).toContain('salary_cycles.hotel_day_start');
    expect(
      validatePushNightsAndDates('debts', 'create', { payment_date: '٢٠٢٦-٠١-٠١' })
    ).toContain('debts.payment_date');
    expect(
      validatePushNightsAndDates('booking_price_adjustments', 'create', {
        effective_hotel_day: '',
      })
    ).toContain('effective_hotel_day');
    // الفارغ/null في الاختياري = غير مضبوط شرعي (تقارير ترجع للتاريخ)
    expect(
      validatePushNightsAndDates('payments', 'create', {
        payment_date: '2026-01-01',
        hotel_day_key: '',
      })
    ).toBeNull();
    expect(
      validatePushNightsAndDates('payments', 'create', {
        payment_date: '2026-01-01',
        hotel_day_key: null,
      })
    ).toBeNull();
  });
});

describe('nights/dates validation: absurd night counts and negative rates', () => {
  it.each([
    ['calculated_nights 999', { calculated_nights: 999 }],
    ['calculated_nights 367 (over leap-year bound)', { calculated_nights: 367 }],
    ['calculated_nights "abc"', { calculated_nights: 'abc' }],
    ['calculated_nights numeric string', { calculated_nights: '5' }],
    ['calculated_nights negative', { calculated_nights: -1 }],
    ['calculated_nights fractional', { calculated_nights: 2.5 }],
    ['expected_nights negative', { expected_nights: -3 }],
    ['total_nights_cached 999', { total_nights_cached: 999 }],
  ])('rejects booking with %s', async (_label, overrides) => {
    const auth = await adminAuthHeader();
    const payload = bookingPayload(overrides);
    const body = await push(auth, [pushOp('bookings', 'create', payload)]);
    expect(body.summary.failed).toBe(1);
    expect(body.results[0].status).toBe('validation_error');
    expect(body.results[0].error).toContain('between 0 and 366');
    expect(await rowOf('bookings', payload.local_uuid as string)).toBeNull();
  });

  it.each([
    ['nightly_rate negative', { nightly_rate: -5000 }],
    ['base_rate negative', { base_rate: -1 }],
    ['final_rate negative', { final_rate: -0.5 }],
    ['nightly_rate string', { nightly_rate: '50000' }],
    ['sequence negative', { sequence: -1 }],
    ['sequence 999', { sequence: 999 }],
  ])('rejects booking_night with %s', async (_label, overrides) => {
    const auth = await adminAuthHeader();
    const payload = nightPayload(overrides);
    const body = await push(auth, [pushOp('booking_nights', 'create', payload)]);
    expect(body.summary.failed).toBe(1);
    expect(body.results[0].status).toBe('validation_error');
    expect(await rowOf('booking_nights', payload.local_uuid as string)).toBeNull();
  });

  it('accepts boundary nights 0 and 366 and a negative adjustment (discount)', async () => {
    const auth = await adminAuthHeader();
    const zero = bookingPayload({ calculated_nights: 0, expected_nights: 0, total_nights_cached: 0 });
    const max = bookingPayload({ calculated_nights: 366, expected_nights: 366, total_nights_cached: 366 });
    const night = nightPayload({ adjustment: -5000, final_rate: 45000 });
    const body = await push(auth, [
      pushOp('bookings', 'create', zero),
      pushOp('bookings', 'create', max),
      pushOp('booking_nights', 'create', night),
    ]);
    expect(body.summary.success).toBe(3);
    expect((await rowOf('bookings', max.local_uuid as string))?.calculated_nights).toBe(366);
    expect((await rowOf('booking_nights', night.local_uuid as string))?.adjustment).toBe(-5000);
  });
});

describe('nights/dates validation: legitimate pushes keep working', () => {
  it('accepts ISO datetimes, null/empty optional keys, and null checkout', async () => {
    const auth = await adminAuthHeader();
    const booking = bookingPayload({
      checkin_date: '2026-01-01T14:01:00.000',
      checkout_date: null,
      hotel_day_checkout: null,
    });
    const payment = paymentPayload({
      payment_date: '2026-01-01T10:30:00',
      hotel_day_key: '',
    });
    const night = nightPayload({
      night_start: '2026-01-01T14:01:00.000',
      night_end: '2026-01-02T14:01:00.000',
    });
    const body = await push(auth, [
      pushOp('bookings', 'create', booking),
      pushOp('payments', 'create', payment),
      pushOp('booking_nights', 'create', night),
    ]);
    expect(body.summary.success).toBe(3);
    expect(await rowOf('bookings', booking.local_uuid as string)).not.toBeNull();
    expect(await rowOf('payments', payment.local_uuid as string)).not.toBeNull();
    expect(await rowOf('booking_nights', night.local_uuid as string)).not.toBeNull();
  });

  it('keeps price_adjustments empty hotel_day_key derivation (gap #23)', async () => {
    const auth = await adminAuthHeader();
    const payload = {
      ...base,
      local_uuid: uniqueUuid('padj'),
      target_type: 'room',
      target_uuid: PRICE_ROOM_UUID,
      adjustment_type: 'price_change',
      previous_value: 40000,
      new_value: 50000,
      reason: 'تحديث سعر',
      effective_date: '2027-06-01',
      applied_by: 'admin',
      hotel_day_key: '',
    };
    const body = await push(auth, [pushOp('price_adjustments', 'create', payload)]);
    expect(body.summary.success).toBe(1);
    expect((await rowOf('price_adjustments', payload.local_uuid))?.hotel_day_key).toBe('2027-06-01');
  });

  it('isolates a bad op: the good op in the same batch still applies', async () => {
    const auth = await adminAuthHeader();
    const bad = bookingPayload({ calculated_nights: 999 });
    const good = bookingPayload({ room_number: '102' });
    const body = await push(auth, [
      pushOp('bookings', 'create', bad),
      pushOp('bookings', 'create', good),
    ]);
    expect(body.summary.success).toBe(1);
    expect(body.summary.failed).toBe(1);
    expect(await rowOf('bookings', good.local_uuid as string)).not.toBeNull();
  });

  it('delete ops are not blocked by corrupt fields (burying a bad row stays possible)', async () => {
    const auth = await adminAuthHeader();
    const booking = bookingPayload();
    await push(auth, [pushOp('bookings', 'create', booking)]);
    const body = await push(auth, [
      pushOp(
        'bookings',
        'delete',
        {
          ...base,
          local_uuid: booking.local_uuid,
          checkin_date: '٢٠٢٦-٠١-٠١',
          calculated_nights: 999,
        },
        {
          vectorClock: '{"device-A":99}',
          updatedAt: Math.floor(Date.now() / 1000) + 1000,
        }
      ),
    ]);
    expect(body.summary.success).toBe(1);
    const row = await rowOf('bookings', booking.local_uuid as string);
    expect(row?.deleted_at).not.toBeNull();
  });
});

describe('nights/dates validation: D1 layer (schema CHECK + migration 0022)', () => {
  it('schema.sql CHECKs reject direct SQL writes bypassing sync', async () => {
    await expect(
      env.DB.prepare(
        `INSERT INTO bookings (room_number, guest_name, guest_phone, guest_nationality,
           checkin_date, status, calculated_nights, local_uuid, created_at, updated_at)
         VALUES ('1', 'g', '7', 'y', '2026-01-01', 'x', 999, ?, 1, 1)`
      )
        .bind(uniqueUuid('direct'))
        .run()
    ).rejects.toThrow(/chk_bookings_calculated_nights/);

    await expect(
      env.DB.prepare(
        `INSERT INTO booking_nights (booking_local_id, hotel_day_key, night_start,
           night_end, nightly_rate, local_uuid, created_at, updated_at)
         VALUES (1, '2026-01-01', '2026-01-01', '2026-01-02', -5, ?, 1, 1)`
      )
        .bind(uniqueUuid('direct'))
        .run()
    ).rejects.toThrow(/chk_booking_nights_nightly_rate/);

    // تصنيف الخطأ يحمل اسم القيد لا 'check' العام
    expect(
      classifyPushError('CHECK constraint failed: chk_bookings_calculated_nights')
    ).toEqual({ status: 'validation_error', constraint: 'chk_bookings_calculated_nights' });
  });

  it('migration 0022 triggers guard a legacy table without touching existing rows', async () => {
    // جدول bookings قديم بلا قيود CHECK (شكل ما قبل 0022) + صف فاسد قائم
    await env.DB.prepare('DROP TABLE bookings').run();
    await env.DB.prepare(
      `CREATE TABLE bookings (
         id INTEGER PRIMARY KEY, guest_name TEXT, checkin_date TEXT,
         checkout_date TEXT, actual_checkout TEXT, expected_nights INTEGER,
         calculated_nights INTEGER, total_nights_cached INTEGER,
         hotel_day_checkin TEXT, hotel_day_checkout TEXT, local_uuid TEXT)`
    ).run();
    await env.DB.prepare(
      `INSERT INTO bookings VALUES (1, 'old', '٢٠٢٦-٠١-٠١', NULL, NULL,
         999, 999, 999, '٢٠٢٦-٠١-٠١', NULL, 'legacy-booking')`
    ).run();

    // D1 exec لا يقبل ملفاً يبدأ بتعليقات، ومقسّم helpers لا يفهم
    // أجسام المشغّلات — نطبّق كل CREATE TRIGGER عبارةً واحدة
    // (كما يفعل wrangler d1 execute --file في الإنتاج).
    const triggerStatements = migration0022
      .split('\n')
      .filter((line) => !line.trimStart().startsWith('--'))
      .join('\n')
      .split(/END;\s*/)
      .map((s) => s.trim())
      .filter((s) => s.length > 0)
      .map((s) => `${s}\nEND;`);
    expect(triggerStatements).toHaveLength(46);
    for (const stmt of triggerStatements) {
      await env.DB.prepare(stmt).run();
    }
    const triggers = await env.DB.prepare(
      "SELECT COUNT(*) AS c FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'trg_0022_%'"
    ).first<{ c: number }>();
    expect(triggers?.c).toBe(46);

    // تعديل حقل غير محروس في الصف الفاسد القائم يمرّ (لا كسر بيانات قائمة)
    await env.DB.prepare("UPDATE bookings SET guest_name = 'renamed' WHERE id = 1").run();
    // إصلاح الصف الفاسد لقيم صالحة يمرّ
    await env.DB.prepare(
      `UPDATE bookings SET checkin_date = '2026-01-01', expected_nights = 3,
         calculated_nights = 3, total_nights_cached = 3,
         hotel_day_checkin = '2026-01-01' WHERE id = 1`
    ).run();
    // إدخال فساد جديد يُرفض صراحة
    await expect(
      env.DB.prepare('UPDATE bookings SET calculated_nights = 888 WHERE id = 1').run()
    ).rejects.toThrow(/validation_error: bookings\.calculated_nights/);
    await expect(
      env.DB.prepare(
        `INSERT INTO payments (amount, payment_date, payment_method, revenue_type,
           local_uuid, created_at, updated_at)
         VALUES (100, '٢٠٢٦-٠١-٠١', 'cash', 'room', ?, 1, 1)`
      )
        .bind(uniqueUuid('direct'))
        .run()
    ).rejects.toThrow(/validation_error: payments\.payment_date/);
  });
});
