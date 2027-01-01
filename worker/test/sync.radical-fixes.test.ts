// ═══════════════════════════════════════════════════════════════
//  sync.radical-fixes.test.ts — إصلاحات جذرية عند حدود sync
//
//  قبول بالأرقام لكل بند: لقطة سحب H لا يقع تعديل أثناءها خلف
//  المؤشر، قبر cancelled-gap يجعل الفجوة 400 لا 600، مدير يخصم
//  بلا مفتاح والرجعي للمدير وحده، تحقق دلالي مال/روابط/اكتمال،
//  بوابات actor للإنشاء/التعديل/الحذف، دفعة محسوبة موحدة،
//  تواريخ مصروفات/صندوق/سحوبات وإزاحة منطقة، ترحيل 0022 في
//  السلاسل، ورفض repair/غير UUID وعملية null قبل أي التزام.
// ═══════════════════════════════════════════════════════════════

import { env, SELF } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { Database, planThreeWayMerge } from '../src/database';
import { buildDailyReport } from '../src/daily-report';
import { loadFinanceInput } from '../src/finance-data';
import packageJson from '../package.json';
import {
  adminAuthHeader,
  pushOp,
  pushOperations,
  resetDb,
  uniqueUuid,
  type PushResponseBody,
} from './helpers';

beforeEach(async () => {
  await resetDb();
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

const BOOKING_UUID = '00000000-0000-4000-8000-000000008001';
const ROOM_UUID = '00000000-0000-4000-8000-000000008002';

async function seedRoomAndBooking(price = 10000): Promise<void> {
  await env.DB.prepare(
    `INSERT INTO rooms (local_uuid, room_number, type, price, status,
       created_at, updated_at, last_modified, version, vector_clock, device_id)
     VALUES (?, '101', 'double', ?, 'available',
       1700000000, 1700000000, 1700000000, 1, '{}', 'device-A')`
  )
    .bind(ROOM_UUID, price)
    .run();
  await env.DB.prepare(
    `INSERT INTO bookings (local_uuid, room_number, guest_name, guest_phone,
       guest_nationality, checkin_date, checkout_date, status,
       created_at, updated_at, last_modified, version, vector_clock, device_id)
     VALUES (?, '101', 'نزيل', '777', 'يمني', '2027-05-30', '2027-06-05',
       'محجوزة', 1700000000, 1700000000, 1700000000, 1, '{}', 'device-A')`
  )
    .bind(BOOKING_UUID)
    .run();
}

async function seedAppUser(
  overrides: Record<string, unknown> = {}
): Promise<string> {
  const localUuid = uniqueUuid('au');
  await env.DB.prepare(
    `INSERT INTO app_users (local_uuid, username, full_name, user_type,
       permissions, active, credentials_version, created_at, updated_at,
       last_modified, version, vector_clock, device_id)
     VALUES (?, ?, ?, ?, ?, 1, 1, 1700000000, 1700000000, 1700000000, 1, '{}', 'device-A')`
  )
    .bind(
      localUuid,
      `user-${localUuid.slice(-4)}`,
      (overrides.full_name as string) ?? 'مستخدم اختبار',
      (overrides.user_type as string) ?? 'employee',
      (overrides.permissions as string) ?? '[]'
    )
    .run();
  return localUuid;
}

function actorOf(uuid: string) {
  return { actor: { appUserUuid: uuid, credentialsVersion: 1 } };
}

function bpaOp(overrides: Record<string, unknown> = {}, actor?: Record<string, unknown>) {
  const localUuid = uniqueUuid('bpa');
  return {
    localUuid,
    op: pushOp(
      'booking_price_adjustments',
      'create',
      {
        ...base,
        local_uuid: localUuid,
        booking_local_uuid: BOOKING_UUID,
        booking_uuid: BOOKING_UUID,
        room_number: '101',
        adjustment_type: 0,
        adjustment_mode: 'per_night',
        amount: 1000,
        reason: 'خصم اختبار',
        effective_hotel_day: '2027-06-01',
        ...overrides,
      },
      actor ?? {}
    ),
  };
}

describe('1) pull snapshot bound H', () => {
  it('a push committed during the pull is excluded whole and arrives next pull, never behind the cursor', async () => {
    await env.DB.prepare(
      `INSERT INTO rooms (local_uuid, room_number, type, price, status,
         created_at, updated_at, last_modified, version, vector_clock, device_id)
       VALUES (?, '101', 'double', 10000, 'available', 100, 100, 100, 1, '{}', 'device-A')`
    )
      .bind(ROOM_UUID)
      .run();
    await env.DB.prepare(
      `INSERT INTO bookings (local_uuid, room_number, guest_name, guest_phone,
         guest_nationality, checkin_date, status,
         created_at, updated_at, last_modified, version, vector_clock, device_id)
       VALUES (?, '101', 'نزيل', '777', 'يمني', '2027-01-01', 'محجوزة',
         140, 140, 140, 1, '{}', 'device-A')`
    )
      .bind(BOOKING_UUID)
      .run();
    await env.DB.prepare('UPDATE sync_clock SET last_ts = 200 WHERE id = 1').run();

    const injectedUuid = uniqueUuid('pay');
    let injected = false;
    const inject = async (sql: string): Promise<void> => {
      if (injected || !sql.startsWith('SELECT * FROM bookings')) return;
      injected = true;
      // دفع متزامن أثناء جلب الجداول: طابع مخصص بعد قراءة H=200.
      await env.DB.prepare('UPDATE sync_clock SET last_ts = 1000 WHERE id = 1').run();
      await env.DB.prepare(
        `INSERT INTO payments (local_uuid, amount, payment_date, payment_method,
           revenue_type, created_at, updated_at, last_modified, version,
           vector_clock, device_id)
         VALUES (?, 5000, '2027-01-01', 'cash', 'room', 1000, 1000, 1000, 1, '{}', 'device-B')`
      )
        .bind(injectedUuid)
        .run();
    };
    const real = env.DB;
    const proxy = {
      prepare(sql: string) {
        const stmt = real.prepare(sql);
        return {
          bind(...args: unknown[]) {
            const bound = stmt.bind(...args);
            return {
              all: async () => {
                await inject(sql);
                return bound.all();
              },
              first: () => bound.first(),
              run: () => bound.run(),
            };
          },
          all: async () => {
            await inject(sql);
            return stmt.all();
          },
          first: () => stmt.first(),
          run: () => stmt.run(),
        };
      },
      batch: (stmts: unknown[]) => real.batch(stmts as never),
    } as unknown as D1Database;

    const page = await new Database(proxy).pullChanges(
      null, 0, 200, undefined, false, false, 'admin', null
    );
    expect(page.changes.map((c) => c.local_uuid)).not.toContain(injectedUuid);
    expect(page.cursor).toBe(140);
    expect(page.has_more).toBe(true);

    const next = await new Database(env.DB).pullChanges(
      null, page.cursor, 200, undefined, false, false, 'admin', null
    );
    expect(next.changes.map((c) => c.local_uuid)).toContain(injectedUuid);
  });

  it('legacy sane rows above the clock are served and the clock advances to them', async () => {
    await env.DB.prepare(
      `INSERT INTO rooms (local_uuid, room_number, type, price, status,
         created_at, updated_at, last_modified, version, vector_clock, device_id)
       VALUES (?, '101', 'double', 10000, 'available', 300, 300, 300, 1, '{}', 'device-A')`
    )
      .bind(ROOM_UUID)
      .run();
    await env.DB.prepare('UPDATE sync_clock SET last_ts = 200 WHERE id = 1').run();
    const page = await new Database(env.DB).pullChanges(
      'rooms', 0, 200, undefined, false, false, 'admin', null
    );
    expect(page.changes).toHaveLength(1);
    expect(page.cursor).toBe(300);
    const clock = await env.DB.prepare('SELECT last_ts FROM sync_clock WHERE id = 1')
      .first<{ last_ts: number }>();
    expect(clock!.last_ts).toBeGreaterThanOrEqual(300);
  });
});

describe('2) cancelled-gap origin across the wire (400 not 600)', () => {
  function nightOp(day: string, uuid: string) {
    return pushOp('booking_nights', 'create', {
      ...base,
      local_uuid: uuid,
      booking_local_id: 1,
      booking_uuid_cache: BOOKING_UUID,
      hotel_day_key: day,
      night_start: day,
      night_end: day,
      nightly_rate: 200,
      base_rate: 200,
      adjustment: 0,
      final_rate: 200,
      sequence: 0,
      origin: 'derived',
    });
  }

  async function pulledLiveTotal(auth: string): Promise<{ total: number; changes: Array<Record<string, unknown>> }> {
    const res = await SELF.fetch(
      'https://example.com/api/sync/pull?cursor=0&limit=200&entity=booking_nights',
      { headers: { Authorization: auth } }
    );
    const body = (await res.json()) as { changes: Array<Record<string, unknown>> };
    const total = body.changes
      .filter((c) => c.deleted_at == null && c.origin !== 'cancelled-gap')
      .reduce((sum, c) => sum + Number(c.final_rate ?? 0), 0);
    return { total, changes: body.changes };
  }

  it('absent gap row: marked tombstone is created and receiver totals 400', async () => {
    const auth = await adminAuthHeader();
    await seedRoomAndBooking(200);
    const n1 = uniqueUuid('n1');
    const gap = uniqueUuid('gap');
    const n3 = uniqueUuid('n3');
    const created = await push(auth, [
      nightOp('2027-06-01', n1),
      nightOp('2027-06-03', n3),
    ]);
    expect(created.summary.success).toBe(2);

    const buried = await push(auth, [
      pushOp('booking_nights', 'delete', {
        ...base,
        local_uuid: gap,
        booking_local_id: 1,
        booking_uuid_cache: BOOKING_UUID,
        hotel_day_key: '2027-06-02',
        night_start: '2027-06-02',
        night_end: '2027-06-02',
        nightly_rate: 200,
        base_rate: 200,
        final_rate: 200,
        origin: 'cancelled-gap',
      }),
    ]);
    expect(buried.summary.success).toBe(1);
    const tombstone = await rowOf('booking_nights', gap);
    expect(tombstone?.origin).toBe('cancelled-gap');
    expect(tombstone?.deleted_at).not.toBeNull();

    const { total, changes } = await pulledLiveTotal(auth);
    expect(total).toBe(400);
    expect(
      changes.find((c) => c.local_uuid === gap)?.origin
    ).toBe('cancelled-gap');
  });

  it('live gap row: delete keeps cancelled-gap origin and receiver totals 400', async () => {
    const auth = await adminAuthHeader();
    await seedRoomAndBooking(200);
    const n1 = uniqueUuid('n1');
    const gap = uniqueUuid('gap');
    const n3 = uniqueUuid('n3');
    await push(auth, [
      nightOp('2027-06-01', n1),
      nightOp('2027-06-02', gap),
      nightOp('2027-06-03', n3),
    ]);
    const buried = await push(auth, [
      pushOp('booking_nights', 'delete', {
        ...base,
        local_uuid: gap,
        booking_uuid_cache: BOOKING_UUID,
        hotel_day_key: '2027-06-02',
        origin: 'cancelled-gap',
      }, { updatedAt: 2000000000 }),
    ]);
    expect(buried.summary.success).toBe(1);
    expect((await rowOf('booking_nights', gap))?.origin).toBe('cancelled-gap');
    expect((await pulledLiveTotal(auth)).total).toBe(400);
  });

  it('origin is substantive in three-way merge for booking_nights only', () => {
    const plan = planThreeWayMerge(
      { origin: 'derived', final_rate: 200 },
      { origin: 'cancelled-gap', final_rate: 200 },
      { origin: 'derived', final_rate: 200 },
      'booking_nights'
    );
    expect(plan.appliedFields).toContain('origin');
    expect(plan.data.origin).toBe('cancelled-gap');
  });
});

describe('3) manager discount parity + retroactive gate', () => {
  it('discounts are manager-only (a payments.discount key grants nothing); retroactive is manager-only; settlement lump is manager-only', async () => {
    const auth = await adminAuthHeader();
    await seedRoomAndBooking();
    const manager = await seedAppUser({ user_type: 'manager', permissions: '[]' });
    const keyHolder = await seedAppUser({ permissions: '["payments.discount"]' });
    const supervisor = await seedAppUser({
      user_type: 'supervisor',
      permissions: '["payments"]',
    });

    expect((await push(auth, [bpaOp({}, actorOf(manager)).op])).summary.success).toBe(1);
    const sup = await push(auth, [bpaOp({}, actorOf(supervisor)).op]);
    expect(sup.results[0].status).toBe('permission_revoked');

    // ✅ (2027-01-02) سياسة «المدير فقط» (b16fd742/3518dd35): مفتاح
    // payments.discount لم يعد يمنح الخصم لأي دور — صاحبه يُرفض على
    // بوابة الخصم نفسها قبل أي فحص رجعي، وبلا كتابة.
    const keyPlain = bpaOp({}, actorOf(keyHolder));
    const plainKey = await push(auth, [keyPlain.op]);
    expect(plainKey.results[0].status).toBe('permission_revoked');
    expect(plainKey.results[0].error).toContain('payments.discount');
    expect(await rowOf('booking_price_adjustments', keyPlain.localUuid)).toBeNull();

    // الرجعي للمدير وحده: supervisor/موظف ولو ملك المفتاح لا يصلون إليه
    // (يُرفضون على بوابة الخصم نفسها أولاً)، والمدير يمر.
    const retro = { effective_hotel_day: '2026-01-01' };
    const supRetro = await push(auth, [bpaOp(retro, actorOf(supervisor)).op]);
    expect(supRetro.results[0].status).toBe('permission_revoked');
    expect(supRetro.results[0].error).toContain('payments.discount');
    expect((await push(auth, [bpaOp(retro, actorOf(manager)).op])).summary.success).toBe(1);

    // خصم تسوية مقطوع على ليالٍ منقضية: يمر للمدير كما في Android.
    const settlement = await push(auth, [
      bpaOp(
        {
          adjustment_mode: 'total',
          amount: 2000,
          effective_hotel_day: '2026-01-01',
          end_hotel_day: '2026-01-03',
        },
        actorOf(manager)
      ).op,
    ]);
    expect(settlement.summary.success).toBe(1);
  });
});

describe('4) semantic push validation', () => {
  it('rejects negative/fractional/oversized amounts, dangling links and incomplete creates', async () => {
    const auth = await adminAuthHeader();
    await seedRoomAndBooking();
    const payment = (overrides: Record<string, unknown>) =>
      pushOp('payments', 'create', {
        ...base,
        local_uuid: uniqueUuid('pay'),
        amount: 1000,
        booking_uuid_cache: BOOKING_UUID,
        room_number: '101',
        payment_date: '2027-06-01',
        payment_method: 'cash',
        revenue_type: 'room',
        ...overrides,
      });
    for (const op of [
      payment({ amount: -100 }),
      payment({ amount: 100.5 }),
      payment({ amount: 200_000_000 }),
      payment({ amount: 0 }),
      payment({ booking_uuid_cache: uniqueUuid('ghost') }),
      payment({ room_number: '999' }),
      payment({ payment_method: undefined }),
      payment({ amount: -100, reference_number: 'REFUND:x' }),
    ]) {
      const body = await push(auth, [op]);
      expect(body.summary.success).toBe(0);
      expect(body.results[0].status).toBe('validation_error');
    }
    // رد مغادرة سالب مقيد بمرجعه وحجزه يمر.
    const refund = await push(auth, [
      payment({ amount: -100, reference_number: 'CHECKOUT_REFUND:2027-06-01' }),
    ]);
    expect(refund.summary.success).toBe(1);
  });

  it('price adjustment requires reason/period and proportional cap; applied_by/at stamped from actor', async () => {
    const auth = await adminAuthHeader();
    await seedRoomAndBooking(10000);
    const manager = await seedAppUser({
      user_type: 'manager',
      permissions: '[]',
      full_name: 'المدير العام',
    });
    for (const overrides of [
      { reason: '' },
      { adjustment_mode: 'total' },
      { amount: 10000 },
      { adjustment_type: 7 },
      { end_hotel_day: '2027-05-01' },
    ]) {
      const body = await push(auth, [bpaOp(overrides, actorOf(manager)).op]);
      expect(body.summary.success).toBe(0);
      expect(body.results[0].status).toBe('validation_error');
    }
    const stamped = bpaOp(
      { applied_by: 'ادعاء عميل', applied_at: 1 },
      actorOf(manager)
    );
    expect((await push(auth, [stamped.op])).summary.success).toBe(1);
    const row = await rowOf('booking_price_adjustments', stamped.localUuid);
    expect(row?.applied_by).toBe('المدير العام');
    expect(row?.applied_at).toBe(1700000000);
  });
});

describe('5) actor gates: payment create/update/un-void, booking delete/update, debt create', () => {
  it('view-only employee cannot create/update payments, delete/update bookings, or create debts', async () => {
    const auth = await adminAuthHeader();
    await seedRoomAndBooking();
    const viewer = await seedAppUser({
      permissions: '["bookings.view","payments.view","debts.view"]',
    });
    const actor = actorOf(viewer);

    // إنشاء دفعة بدخول وحدة المدفوعات (payments.view) يمر كما Android.
    const payUuid = uniqueUuid('pay');
    const created = await push(auth, [
      pushOp('payments', 'create', {
        ...base, local_uuid: payUuid, amount: 1000,
        booking_uuid_cache: BOOKING_UUID, room_number: '101',
        payment_date: '2027-06-01', payment_method: 'cash', revenue_type: 'room',
      }, actor),
    ]);
    expect(created.summary.success).toBe(1);

    const payRow = await rowOf('payments', payUuid);
    const amountEdit = await push(auth, [
      pushOp('payments', 'update', { ...payRow, amount: 2000, version: 2 }, actor),
    ]);
    expect(amountEdit.results[0].status).toBe('permission_revoked');

    const pendingEdit = await push(auth, [
      pushOp('payments', 'update', { ...payRow, is_pending_balance: 1, version: 2 }, actor),
    ]);
    expect(pendingEdit.results[0].status).toBe('permission_revoked');

    // فك إبطال: مبطلة قائمة تُمسح علاماتها بلا بوابة إلغاء.
    await env.DB.prepare(
      'UPDATE payments SET is_voided = 1, void_reason = ? WHERE local_uuid = ?'
    )
      .bind('خطأ', payUuid)
      .run();
    const voidedRow = await rowOf('payments', payUuid);
    const unvoid = await push(auth, [
      pushOp('payments', 'update', {
        ...voidedRow, is_voided: 0, void_reason: null, version: 3,
      }, actor),
    ]);
    expect(unvoid.results[0].status).toBe('permission_revoked');

    const bookingDelete = await push(auth, [
      pushOp('bookings', 'delete', { ...base, local_uuid: BOOKING_UUID }, actor),
    ]);
    expect(bookingDelete.results[0].status).toBe('permission_revoked');

    const bookingRow = await rowOf('bookings', BOOKING_UUID);
    const bookingEdit = await push(auth, [
      pushOp('bookings', 'update', { ...bookingRow, guest_name: 'آخر', version: 2 }, actor),
    ]);
    expect(bookingEdit.results[0].status).toBe('permission_revoked');

    // إنشاء دين بدخول وحدة الديون يمر؛ بلا دخول يُرفض.
    const debt = await push(auth, [
      pushOp('debts', 'create', {
        ...base, local_uuid: uniqueUuid('debt'), guest_name: 'نزيل',
        checkin_date: '2027-06-01', checkout_date: '2027-06-03',
        total_amount: 1000, paid_amount: 0, remaining_amount: 1000,
        payment_date: '2027-06-01',
      }, actor),
    ]);
    expect(debt.summary.success).toBe(1);
    const noEntry = await seedAppUser({ permissions: '[]' });
    const debtDenied = await push(auth, [
      pushOp('debts', 'create', {
        ...base, local_uuid: uniqueUuid('debt'), guest_name: 'نزيل',
        checkin_date: '2027-06-01', checkout_date: '2027-06-03',
        total_amount: 1000, paid_amount: 0, remaining_amount: 1000,
        payment_date: '2027-06-01',
      }, actorOf(noEntry)),
    ]);
    expect(debtDenied.results[0].status).toBe('permission_revoked');
  });
});

describe('6) counted payment definition matches Android on every surface', () => {
  it('any void marker and active-booking refund excluded in daily report, finance and paid cache', async () => {
    await seedRoomAndBooking();
    const departedUuid = uniqueUuid('booking');
    await env.DB.prepare(
      `INSERT INTO bookings (local_uuid, room_number, guest_name, guest_phone,
         guest_nationality, checkin_date, checkout_date, actual_checkout, status,
         created_at, updated_at, last_modified, version, vector_clock, device_id)
       VALUES (?, '102', 'مغادر', '777', 'يمني', '2027-05-30', '2027-06-01',
         '2027-06-01', 'checked_out', 1700000000, 1700000000, 1700000000, 1, '{}', 'device-A')`
    )
      .bind(departedUuid)
      .run();
    const day = '2027-06-01';
    const seedPayment = async (overrides: Record<string, unknown>) => {
      const row: Record<string, unknown> = {
        local_uuid: uniqueUuid('pay'),
        amount: 0,
        booking_uuid_cache: BOOKING_UUID,
        room_number: '101',
        payment_date: day,
        hotel_day_key: day,
        payment_method: 'cash',
        revenue_type: 'room',
        is_voided: 0,
        voided_at: null,
        void_reason: null,
        is_pending_balance: 0,
        reference_number: null,
        ...overrides,
      };
      const cols = Object.keys(row);
      await env.DB.prepare(
        `INSERT INTO payments (${cols.join(', ')}, created_at, updated_at,
           last_modified, version, vector_clock, device_id)
         VALUES (${cols.map(() => '?').join(', ')},
           1700000000, 1700000000, 1700000000, 1, '{}', 'device-A')`
      )
        .bind(...cols.map((c) => row[c]))
        .run();
    };
    await seedPayment({ amount: 10000 });
    await seedPayment({ amount: 7000, voided_at: 1700000100 });
    await seedPayment({ amount: 6000, void_reason: 'إلغاء' });
    await seedPayment({ amount: 5000, is_voided: 1 });
    await seedPayment({ amount: 4000, is_pending_balance: 1 });
    await seedPayment({ amount: -3000, reference_number: 'CHECKOUT_REFUND:1' });
    await seedPayment({
      amount: -2000,
      booking_uuid_cache: departedUuid,
      room_number: '102',
      reference_number: 'CHECKOUT_REFUND:2',
    });

    const report = await buildDailyReport(env.DB, day, day);
    expect(report.finance.revenue).toBe(8000);
    expect(report.finance.voidedAmount).toBe(18000);
    expect(report.finance.voidedCount).toBe(3);
    expect(report.finance.pendingAmount).toBe(4000);

    const finance = await loadFinanceInput(env.DB, '2027-01-01');
    const financeTotal = finance.payments.reduce(
      (sum, p) => sum + Number(p.amount ?? 0),
      0
    );
    expect(financeTotal).toBe(8000);

    const recompute = await new Database(env.DB).recomputeActiveBookingPaidCache();
    const diff = recompute.diffs.find((d) => d.local_uuid === BOOKING_UUID);
    expect(diff?.computed).toBe(10000);
  });
});

describe('7) expense/cash/withdrawal dates and timezone offset range', () => {
  it('rejects Arabic/malformed dates and out-of-range offsets; epoch withdrawal passes', async () => {
    const auth = await adminAuthHeader();
    const expense = (date: string) =>
      pushOp('expenses', 'create', {
        ...base, local_uuid: uniqueUuid('exp'), description: 'تشغيل',
        amount: 500, expense_type: 'تشغيل', expense_kind: 'normal', date,
      });
    expect((await push(auth, [expense('٢٠٢٧-٠٦-٠١')])).summary.success).toBe(0);
    expect((await push(auth, [expense('2027-06-01')])).summary.success).toBe(1);

    const cash = (transactionTime: string) =>
      pushOp('cash_transactions', 'create', {
        ...base, local_uuid: uniqueUuid('cash'), transaction_type: 'in',
        amount: 500, transaction_time: transactionTime,
      });
    expect((await push(auth, [cash('2027-06-01T10:00:00+99:99')])).summary.success).toBe(0);
    expect((await push(auth, [cash('2027-06-01T10:00:00+14:01')])).summary.success).toBe(0);
    expect((await push(auth, [cash('2027-06-01T10:00:00+03:00')])).summary.success).toBe(1);
    expect((await push(auth, [cash('2027-06-01T10:00:00garbage')])).summary.success).toBe(0);

    const employeeUuid = uniqueUuid('emp');
    await env.DB.prepare(
      `INSERT INTO employees (local_uuid, name, basic_salary, status,
         created_at, updated_at, last_modified, version, vector_clock, device_id)
       VALUES (?, 'موظف', 50000, 'active', 1700000000, 1700000000, 1700000000, 1, '{}', 'device-A')`
    )
      .bind(employeeUuid)
      .run();
    const withdrawal = (withdrawDate: unknown) =>
      pushOp('salary_withdrawals', 'create', {
        ...base, local_uuid: uniqueUuid('wd'), employee_id: 1,
        employee_uuid: employeeUuid, amount: 1000, withdraw_date: withdrawDate,
      });
    expect((await push(auth, [withdrawal('٢٠٢٧-٠٦-٠١')])).summary.success).toBe(0);
    expect((await push(auth, [withdrawal(1780000000000)])).summary.success).toBe(1);
  });
});

describe('8) migration 0022 in apply chains', () => {
  it('remote:full ends with 0022 after 0021 and individual scripts exist', () => {
    const scripts = (packageJson as { scripts: Record<string, string> }).scripts;
    const full = scripts['db:migrate:remote:full']!;
    expect(full.indexOf('0021_sync_pull_indexes.sql')).toBeGreaterThan(-1);
    expect(full.indexOf('0022_nights_dates_validation.sql')).toBeGreaterThan(
      full.indexOf('0021_sync_pull_indexes.sql')
    );
    expect(scripts['db:migrate:nights-dates-validation']).toContain('--local');
    expect(scripts['db:migrate:nights-dates-validation']).toContain('0022');
    expect(scripts['db:migrate:nights-dates-validation:remote']).toContain('--remote');
    expect(scripts['db:migrate:nights-dates-validation:remote']).toContain('0022');
  });
});

describe('9) repair/UUID identity and null operation batch', () => {
  it('rejects repair and non-UUID creates; v5 identity and device identity pass', async () => {
    const auth = await adminAuthHeader();
    const room = (localUuid: string) =>
      pushOp('rooms', 'create', {
        ...base, local_uuid: localUuid, room_number: `R${Math.random()}`,
        type: 'double', price: 10000, status: 'available',
      });
    expect((await push(auth, [room('repair:rooms:1')])).summary.success).toBe(0);
    expect((await push(auth, [room('room-abc')])).summary.success).toBe(0);
    // UUID v5 حتمي (قبور/ليالٍ) شرعي.
    expect(
      (await push(auth, [room('6ba7b810-9dad-51d1-80b4-00c04fd430c8')]))
        .summary.success
    ).toBe(1);
    const device = await push(auth, [
      pushOp('devices', 'create', {
        ...base, local_uuid: 'cf_dev_1700000000000',
        device_id: 'cf_dev_1700000000000', device_name: 'front-desk',
      }),
    ]);
    expect(device.summary.success).toBe(1);
  });

  it('null operation rejects the whole batch before any commit', async () => {
    const auth = await adminAuthHeader();
    const validUuid = uniqueUuid('room');
    const res = await SELF.fetch('https://example.com/api/sync/push', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: auth },
      body: JSON.stringify({
        operations: [
          pushOp('rooms', 'create', {
            ...base, local_uuid: validUuid, room_number: '777',
            type: 'double', price: 10000, status: 'available',
          }),
          null,
        ],
      }),
    });
    expect(res.status).toBe(400);
    expect(await rowOf('rooms', validUuid)).toBeNull();
  });
});
