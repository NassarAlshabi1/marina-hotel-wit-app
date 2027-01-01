// ═══════════════════════════════════════════════════════════════
//  sync.push.actor-permissions.test.ts — فحص actor خادمياً
//
//  عملية push تحمل actor اختيارياً (منشئها البشري على الجهاز)؛
//  الخادم يعيد فحص حسابه بحالته الحالية في D1 قبل التنفيذ الذري:
//  غائب/محذوف/معطّل أو عملية حساسة سُحبت صلاحيتها أثناء الأوفلاين
//  → success:false + status:'permission_revoked' بلا كتابة. غياب
//  actor مع حساب خدمة مميّز = السلوك الحالي، وحساس بلا actor من
//  staff يُرفض، وإعادة تشغيل عملية ملتزمة بالمفتاح نفسه تعيد
//  نتيجتها ولو سُحبت الصلاحية بعدها، ونسخة اعتمادات لا تطابق
//  الحالية تُرفض (جلسة لم تعد صالحة) مع سجل تدقيق.
// ═══════════════════════════════════════════════════════════════

import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import {
  actorGateForOperation,
  actorGatesForOperation,
  buildActorCommitGuard,
  evaluateActorAccess,
  parseActorPermissions,
  validateActorShape,
  type ActorGate,
} from '../src/actor-access';
import { Database } from '../src/database';
import { SELF } from 'cloudflare:test';
import {
  adminAuthHeader,
  pushOp,
  pushOperations,
  resetDb,
  uniqueUuid,
  type PushResponseBody,
} from './helpers';

const DISCOUNT_BOOKING_UUID = '00000000-0000-4000-8000-000000009001';

beforeEach(async () => {
  await resetDb();
  // حجز هدف تعديلات السعر: رابط موجود وغرفة بسعر ليلة معروف
  // للسقف التناسبي (عقد التحقق الدلالي الجديد).
  await env.DB.prepare(
    `INSERT INTO rooms (local_uuid, room_number, type, price, status,
       created_at, updated_at, last_modified, version, vector_clock, device_id)
     VALUES ('00000000-0000-4000-8000-000000009002', '101', 'double', 10000,
       'available', 1700000000, 1700000000, 1700000000, 1, '{}', 'device-A')`
  ).run();
  await env.DB.prepare(
    `INSERT INTO bookings (local_uuid, room_number, guest_name, guest_phone,
       guest_nationality, checkin_date, checkout_date, status,
       created_at, updated_at, last_modified, version, vector_clock, device_id)
     VALUES (?, '101', 'نزيل', '777', 'يمني', '2027-05-30', '2027-06-05',
       'محجوزة', 1700000000, 1700000000, 1700000000, 1, '{}', 'device-A')`
  )
    .bind(DISCOUNT_BOOKING_UUID)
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

/** زرع حساب app_users في D1 مباشرة — الحالة الحالية التي يحكم بها الفحص. */
async function seedAppUser(
  overrides: Record<string, unknown> = {}
): Promise<string> {
  const localUuid = (overrides.local_uuid as string) ?? uniqueUuid('au');
  await env.DB.prepare(
    `INSERT INTO app_users (local_uuid, username, full_name, user_type,
       permissions, active, credentials_version, created_at, updated_at,
       deleted_at, last_modified, version, vector_clock, device_id)
     VALUES (?, ?, ?, ?, ?, ?, ?, 1700000000, 1700000000, ?, 1700000000, 1, '{}', 'device-A')`
  )
    .bind(
      localUuid,
      `user-${localUuid}`,
      'مستخدم اختبار',
      (overrides.user_type as string) ?? 'employee',
      (overrides.permissions as string | null) ?? '[]',
      (overrides.active as number) ?? 1,
      (overrides.credentials_version as number) ?? 1,
      (overrides.deleted_at as number | null) ?? null
    )
    .run();
  return localUuid;
}

function actorOf(appUserUuid: string, credentialsVersion = 1) {
  return { actor: { appUserUuid, credentialsVersion } };
}

function discountOp(actor?: Record<string, unknown>) {
  const localUuid = uniqueUuid('bpa');
  const op = pushOp(
    'booking_price_adjustments',
    'create',
    {
      ...base,
      local_uuid: localUuid,
      booking_local_uuid: DISCOUNT_BOOKING_UUID,
      booking_uuid: DISCOUNT_BOOKING_UUID,
      room_number: '101',
      adjustment_type: 0,
      adjustment_mode: 'per_night',
      amount: 1000,
      reason: 'خصم اختبار',
      effective_hotel_day: '2027-06-01',
    },
    actor ?? {}
  );
  return { op, localUuid };
}

function bookingOp(actor?: Record<string, unknown>) {
  const localUuid = uniqueUuid('booking');
  const op = pushOp(
    'bookings',
    'create',
    {
      ...base,
      local_uuid: localUuid,
      room_number: '101',
      guest_name: 'نزيل',
      guest_phone: '777',
      guest_nationality: 'يمني',
      checkin_date: '2026-12-24',
      checkout_date: '2026-12-26',
      status: 'محجوزة',
    },
    actor ?? {}
  );
  return { op, localUuid };
}

describe('actor push permission recheck (integration)', () => {
  it('disabled account is rejected for any operation and nothing is written', async () => {
    const auth = await adminAuthHeader();
    const userUuid = await seedAppUser({ active: 0, permissions: '["all"]' });
    const { op, localUuid } = bookingOp(actorOf(userUuid));

    const body = await push(auth, [op]);

    expect(body.summary.success).toBe(0);
    expect(body.results[0].success).toBe(false);
    expect(body.results[0].status).toBe('permission_revoked');
    expect(body.results[0].error).toContain('معطّل');
    expect(await rowOf('bookings', localUuid)).toBeNull();
  });

  it('missing or deleted account is rejected', async () => {
    const auth = await adminAuthHeader();
    const deletedUuid = await seedAppUser({ deleted_at: 1700000100 });

    for (const uuid of [uniqueUuid('ghost'), deletedUuid]) {
      const { op, localUuid } = bookingOp(actorOf(uuid));
      const body = await push(auth, [op]);
      expect(body.results[0].success).toBe(false);
      expect(body.results[0].status).toBe('permission_revoked');
      expect(await rowOf('bookings', localUuid)).toBeNull();
    }
  });

  it('discount after payments.discount is revoked in D1 is rejected and not written', async () => {
    const auth = await adminAuthHeader();
    // ✅ (2027-01-02) سياسة «المدير فقط»: الخصم يُمنح بدور manager لا
    // بمفتاح payments.discount، فالسحب هنا خفض الدور إلى موظف.
    const userUuid = await seedAppUser({
      user_type: 'manager',
      permissions: '["payments"]',
      credentials_version: 3,
    });

    // قبل السحب: الخصم يمر.
    const before = discountOp(actorOf(userUuid, 3));
    expect((await push(auth, [before.op])).summary.success).toBe(1);

    // السحب في D1 (الدور يُخفض والنسخة تتقدم) بينما الجهاز أوفلاين.
    await env.DB.prepare(
      'UPDATE app_users SET user_type = ?, credentials_version = 4 WHERE local_uuid = ?'
    )
      .bind('employee', userUuid)
      .run();

    // عملية أُنشئت بالنسخة القديمة تصل بعد إعادة الاتصال → رفض بلا كتابة.
    const after = discountOp(actorOf(userUuid, 3));
    const body = await push(auth, [after.op]);
    expect(body.results[0].success).toBe(false);
    expect(body.results[0].status).toBe('permission_revoked');
    expect(body.results[0].error).toContain('payments.discount');
    expect(await rowOf('booking_price_adjustments', after.localUuid)).toBeNull();
  });

  it('stale credentialsVersion is rejected with an audit record; current version passes', async () => {
    const auth = await adminAuthHeader();
    // كلمة المرور/الصلاحيات تغيّرت (النسخة 5) والمفتاح باقٍ؛
    // العملية أُنشئت بجلسة النسخة 2 التي لم تعد صالحة.
    const userUuid = await seedAppUser({
      user_type: 'manager',
      credentials_version: 5,
    });
    const stale = discountOp(actorOf(userUuid, 2));
    const body = await push(auth, [stale.op]);
    expect(body.results[0].success).toBe(false);
    expect(body.results[0].status).toBe('permission_revoked');
    expect(body.results[0].error).toContain('اعتمادات');
    expect(await rowOf('booking_price_adjustments', stale.localUuid)).toBeNull();
    const audits = await env.DB.prepare(
      "SELECT COUNT(*) AS n FROM sync_conflicts WHERE entity_id = ? AND resolution = 'permission_revoked'"
    )
      .bind(stale.localUuid)
      .first<{ n: number }>();
    expect(audits!.n).toBe(1);

    // بعد دخول جديد بالنسخة الحالية تمر العملية نفسها النوع.
    const fresh = discountOp(actorOf(userUuid, 5));
    expect((await push(auth, [fresh.op])).summary.success).toBe(1);
    expect(await rowOf('booking_price_adjustments', fresh.localUuid)).not.toBeNull();
  });

  it('admin user_type and all-permission accounts pass sensitive gates', async () => {
    const auth = await adminAuthHeader();
    const adminUuid = await seedAppUser({ user_type: 'admin', permissions: '[]' });
    const allUuid = await seedAppUser({ permissions: '["all"]' });

    for (const uuid of [adminUuid, allUuid]) {
      const { op, localUuid } = discountOp(actorOf(uuid));
      expect((await push(auth, [op])).summary.success).toBe(1);
      expect(await rowOf('booking_price_adjustments', localUuid)).not.toBeNull();
    }
  });

  it('absent actor keeps current behavior (legacy client / built-in admin)', async () => {
    const auth = await adminAuthHeader();
    // لا حساب app_users أصلاً ولا actor — الخصم يمر كما كان قبل العقد.
    const { op, localUuid } = discountOp();
    const body = await push(auth, [op]);
    expect(body.summary.success).toBe(1);
    expect(await rowOf('booking_price_adjustments', localUuid)).not.toBeNull();

    // وactor:null الصريح (serializeNulls) كالغياب تماماً.
    const nullActor = discountOp({ actor: null });
    expect((await push(auth, [nullActor.op])).summary.success).toBe(1);
  });

  it('replay of a committed operation returns its saved result after revocation', async () => {
    const auth = await adminAuthHeader();
    const userUuid = await seedAppUser({
      user_type: 'manager',
      credentials_version: 1,
    });
    const { op, localUuid } = discountOp(actorOf(userUuid, 1));
    expect((await push(auth, [op])).summary.success).toBe(1);

    // سحب كامل بعد الالتزام: تعطيل + خفض الدور.
    await env.DB.prepare(
      'UPDATE app_users SET user_type = ?, active = 0, credentials_version = 2 WHERE local_uuid = ?'
    )
      .bind('employee', userUuid)
      .run();

    // إعادة الإرسال بالمفتاح نفسه (timeout/انقطاع) تعيد النتيجة المحفوظة.
    const replay = await push(auth, [op]);
    expect(replay.results[0].success).toBe(true);
    expect(replay.results[0].skipped).toBe(true);
    const count = await env.DB.prepare(
      'SELECT COUNT(*) AS n FROM booking_price_adjustments WHERE local_uuid = ?'
    )
      .bind(localUuid)
      .first<{ n: number }>();
    expect(count?.n).toBe(1);
  });

  it('ordinary bookings create from an active account without special keys is accepted', async () => {
    const auth = await adminAuthHeader();
    const userUuid = await seedAppUser({ permissions: '["bookings","bookings.create"]' });
    const { op, localUuid } = bookingOp(actorOf(userUuid));

    const body = await push(auth, [op]);

    expect(body.summary.success).toBe(1);
    expect(await rowOf('bookings', localUuid)).not.toBeNull();
  });

  it('malformed actor is an explicit validation_error, never silently ignored', async () => {
    const auth = await adminAuthHeader();
    for (const actor of [
      'not-an-object',
      { credentialsVersion: 1 },
      { appUserUuid: '', credentialsVersion: 1 },
      { appUserUuid: uniqueUuid('au'), credentialsVersion: 'one' },
      { appUserUuid: uniqueUuid('au'), credentialsVersion: -1 },
    ]) {
      const { op, localUuid } = bookingOp({ actor });
      const body = await push(auth, [op]);
      expect(body.results[0].success).toBe(false);
      expect(body.results[0].status).toBe('validation_error');
      expect(await rowOf('bookings', localUuid)).toBeNull();
    }
  });

  it('salary-kind expense requires employees.withdraw; normal expense does not', async () => {
    const auth = await adminAuthHeader();
    const userUuid = await seedAppUser({ permissions: '["expenses","expenses.create"]' });
    const expenseOp = (kind: string) => {
      const localUuid = uniqueUuid('exp');
      return {
        localUuid,
        op: pushOp(
          'expenses',
          'create',
          {
            ...base,
            local_uuid: localUuid,
            description: 'مصروف اختبار',
            amount: 1000,
            expense_type: 'رواتب',
            expense_kind: kind,
            date: '2026-12-24',
          },
          actorOf(userUuid)
        ),
      };
    };

    const salary = expenseOp('salary_withdrawal');
    const rejected = await push(auth, [salary.op]);
    expect(rejected.results[0].status).toBe('permission_revoked');
    expect(await rowOf('expenses', salary.localUuid)).toBeNull();

    const normal = expenseOp('normal');
    expect((await push(auth, [normal.op])).summary.success).toBe(1);
  });

  it('a legacy non-UUID app_users identity is a valid actor: expenses and salary expenses are stored', async () => {
    const auth = await adminAuthHeader();
    // صف app_users إرثي بهوية ليست UUID (كما تُرحَّل بها بيانات قديمة) —
    // حساب قائم ونشط: منشئ شرعي، والبحث في D1 هو الحكم لا شكل الهوية.
    const legacyUuid = await seedAppUser({
      local_uuid: 'user_1',
      user_type: 'admin',
      permissions: '["all"]',
    });
    const actor = { appUserUuid: legacyUuid, credentialsVersion: 1 };

    const normalUuid = uniqueUuid('exp');
    const normal = await push(auth, [pushOp('expenses', 'create', {
      ...base,
      local_uuid: normalUuid,
      description: 'مع عادل',
      amount: 4000,
      expense_type: 'صيانة',
      expense_kind: 'normal',
      date: '2027-01-01',
      hotel_day_key: '2027-01-01',
    }, { actor })]);
    expect(normal.results[0].success).toBe(true);
    expect(await rowOf('expenses', normalUuid)).not.toBeNull();

    const salaryUuid = uniqueUuid('exp');
    const salary = await push(auth, [pushOp('expenses', 'create', {
      ...base,
      local_uuid: salaryUuid,
      description: '',
      amount: 6000,
      expense_type: 'سحب راتب',
      expense_kind: 'salary_withdrawal',
      date: '2027-01-01',
      hotel_day_key: '2027-01-01',
    }, { actor })]);
    expect(salary.results[0].success).toBe(true);
    expect(await rowOf('expenses', salaryUuid)).not.toBeNull();
  });

  it('an actor identity that matches no app_users row is permission_revoked, never a shape error', async () => {
    const auth = await adminAuthHeader();
    const localUuid = uniqueUuid('exp');
    const body = await push(auth, [pushOp('expenses', 'create', {
      ...base,
      local_uuid: localUuid,
      description: 'مصروف اختبار',
      amount: 1000,
      expense_type: 'اخرى',
      date: '2026-12-24',
    }, { actor: { appUserUuid: 'user_missing', credentialsVersion: 1 } })]);
    expect(body.results[0].success).toBe(false);
    expect(body.results[0].status).toBe('permission_revoked');
    expect(await rowOf('expenses', localUuid)).toBeNull();
  });
});


describe('actor gate bypass closures (integration)', () => {
  it('salary expense without explicit expense_kind is gated by derivation', async () => {
    const auth = await adminAuthHeader();
    const userUuid = await seedAppUser({ permissions: '["expenses","expenses.create"]' });
    const localUuid = uniqueUuid('exp');
    const op = pushOp(
      'expenses',
      'create',
      {
        ...base,
        local_uuid: localUuid,
        description: 'راتب',
        amount: 1000,
        expense_type: 'رواتب',
        date: '2026-12-24',
      },
      actorOf(userUuid)
    );
    const body = await push(auth, [op]);
    expect(body.results[0].status).toBe('permission_revoked');
    expect(await rowOf('expenses', localUuid)).toBeNull();
  });

  it('checkout gate measures D1 state, not a spoofed base; direct discount is gated', async () => {
    const auth = await adminAuthHeader();
    const userUuid = await seedAppUser({ permissions: '["bookings","bookings.view"]' });
    const created = bookingOp();
    expect((await push(auth, [created.op])).summary.success).toBe(1);
    const row = await rowOf('bookings', created.localUuid);
    expect(row!.actual_checkout).toBeNull();

    // base تدّعي أن المغادرة كانت مسجلة أصلاً — D1 يقول فارغة.
    const spoof = pushOp(
      'bookings',
      'update',
      { ...row, actual_checkout: '2026-12-24', version: 2 },
      { ...actorOf(userUuid), base: { actual_checkout: '2026-12-23' }, updatedAt: 2000000000 }
    );
    const spoofBody = await push(auth, [spoof]);
    expect(spoofBody.results[0].status).toBe('permission_revoked');
    expect((await rowOf('bookings', created.localUuid))!.actual_checkout).toBeNull();

    // خصم مباشر على الحجز بلا مفتاح الخصم.
    const discount = pushOp(
      'bookings',
      'update',
      { ...row, discount: 5000, version: 2 },
      { ...actorOf(userUuid), updatedAt: 2000000000 }
    );
    expect((await push(auth, [discount])).results[0].status).toBe('permission_revoked');
    expect(Number((await rowOf('bookings', created.localUuid))!.discount)).toBe(0);

    // تعديل اسم النزيل بلا bookings.update يُرفض (بوابة تعديل
    // حجز غير الخصم — كان يمر لموظف عرض فقط).
    const ordinary = pushOp(
      'bookings',
      'update',
      { ...row, guest_name: 'نزيل آخر', version: 2 },
      { ...actorOf(userUuid), updatedAt: 2000000000 }
    );
    expect((await push(auth, [ordinary])).results[0].status).toBe(
      'permission_revoked'
    );
  });

  it('deletes and settled/completed creates are gated', async () => {
    const auth = await adminAuthHeader();
    const userUuid = await seedAppUser({ permissions: '[]' });
    const actor = actorOf(userUuid);

    const paymentUuid = uniqueUuid('pay');
    const payment = pushOp('payments', 'create', {
      ...base, local_uuid: paymentUuid, amount: 1000,
      booking_uuid_cache: DISCOUNT_BOOKING_UUID, room_number: '101',
      payment_date: '2026-12-24', payment_method: 'cash', revenue_type: 'room',
    });
    expect((await push(auth, [payment])).summary.success).toBe(1);

    const expenseUuid = uniqueUuid('exp');
    const expense = pushOp('expenses', 'create', {
      ...base, local_uuid: expenseUuid, description: 'تشغيل', amount: 500,
      expense_type: 'تشغيل', expense_kind: 'normal', date: '2026-12-24',
    });
    expect((await push(auth, [expense])).summary.success).toBe(1);

    const voidUuid = uniqueUuid('void');
    const voidRow = pushOp('payment_voids', 'create', {
      ...base, local_uuid: voidUuid,
      original_payment_uuid: paymentUuid, original_payment_id: 1,
      booking_uuid: DISCOUNT_BOOKING_UUID, voided_amount: 1000,
      void_reason: 'خطأ', voided_by: 'admin', voided_at: 1700000000,
      voided_at_iso: '2026-12-24', hotel_day_key: '2026-12-24',
    });
    expect((await push(auth, [voidRow])).summary.success).toBe(1);

    for (const [entity, uuid] of [
      ['payments', paymentUuid],
      ['expenses', expenseUuid],
      ['payment_voids', voidUuid],
    ] as const) {
      const del = pushOp(entity, 'delete', { ...base, local_uuid: uuid }, actor);
      const body = await push(auth, [del]);
      expect(body.results[0].status).toBe('permission_revoked');
      expect((await rowOf(entity, uuid))!.deleted_at).toBeNull();
    }

    const debtUuid = uniqueUuid('debt');
    const debt = pushOp('debts', 'create', {
      ...base, local_uuid: debtUuid, guest_name: 'نزيل',
      checkin_date: '2026-12-24', checkout_date: '2026-12-26',
      total_amount: 1000, paid_amount: 1000, remaining_amount: 0,
      payment_date: '2026-12-24', is_settled: 1,
    }, actor);
    expect((await push(auth, [debt])).results[0].status).toBe('permission_revoked');
    expect(await rowOf('debts', debtUuid)).toBeNull();

    const noteUuid = uniqueUuid('note');
    const note = pushOp('shift_notes', 'create', {
      ...base, local_uuid: noteUuid, title: 'ملاحظة', content: 'نص', is_read: 1,
    }, actor);
    expect((await push(auth, [note])).results[0].status).toBe('permission_revoked');
    expect(await rowOf('shift_notes', noteUuid)).toBeNull();
  });

  it('sensitive operation without actor from a staff JWT is rejected', async () => {
    const auth = await adminAuthHeader();
    const reg = await SELF.fetch('https://example.com/api/auth/register', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: auth },
      body: JSON.stringify({ username: 'staff-actor', password: 'staff-pw-123', role: 'staff' }),
    });
    expect(reg.status).toBe(201);
    const staffToken = ((await reg.json()) as { token: string }).token;
    const { op, localUuid } = discountOp();
    const body = await push(`Bearer ${staffToken}`, [op]);
    expect(body.results[0].status).toBe('permission_revoked');
    expect(await rowOf('booking_price_adjustments', localUuid)).toBeNull();
  });

  it('commit guard rechecks at commit time (TOCTOU): revocation after precheck blocks the write', async () => {
    const userUuid = await seedAppUser({
      permissions: '["payments.discount"]',
      credentials_version: 1,
    });
    const actor = { appUserUuid: userUuid, credentialsVersion: 1 };
    const guard = buildActorCommitGuard(actor, ['payments.discount']);
    // السحب يقع بعد بناء الحارس/الفحص المسبق وقبل الالتزام.
    await env.DB.prepare(
      'UPDATE app_users SET permissions = ?, credentials_version = 2 WHERE local_uuid = ?'
    )
      .bind('[]', userUuid)
      .run();
    const { op } = discountOp(actorOf(userUuid));
    const result = await new Database(env.DB).executeOperationAtomically(
      op as never,
      'device-A',
      'admin',
      { actorGuard: guard }
    );
    expect(result.kind).toBe('failed');
    expect((result as { status?: string }).status).toBe('permission_revoked');
    const localUuid = (op as { data: { local_uuid: string } }).data.local_uuid;
    expect(await rowOf('booking_price_adjustments', localUuid)).toBeNull();
    const audits = await env.DB.prepare(
      "SELECT COUNT(*) AS n FROM sync_conflicts WHERE entity_id = ? AND resolution = 'permission_revoked'"
    )
      .bind(localUuid)
      .first<{ n: number }>();
    expect(audits!.n).toBe(1);
  });

  it('commit guard SQL agrees with evaluateActorAccess across accounts and gates', async () => {
    const cases: Array<{
      row: Record<string, unknown>;
      gates: ActorGate[];
      version: number;
    }> = [
      { row: { user_type: 'employee', permissions: '["payments.discount"]', active: 1, credentials_version: 1 }, gates: ['payments.discount'], version: 1 },
      { row: { user_type: 'manager', permissions: '["payments"]', active: 1, credentials_version: 1 }, gates: ['payments.discount'], version: 1 },
      { row: { user_type: 'manager', permissions: 'payments,employees', active: 1, credentials_version: 1 }, gates: ['payments.void'], version: 1 },
      { row: { user_type: 'supervisor', permissions: '["notes"]', active: 1, credentials_version: 1 }, gates: ['notes.complete'], version: 1 },
      { row: { user_type: 'employee', permissions: '["expenses","expenses.delete"]', active: 1, credentials_version: 1 }, gates: ['expenses.delete'], version: 1 },
      { row: { user_type: 'employee', permissions: '["all"]', active: 0, credentials_version: 1 }, gates: ['employees.withdraw'], version: 1 },
      { row: { user_type: 'admin', permissions: '[]', active: 1, credentials_version: 3 }, gates: ['payments.discount', 'bookings.checkout'], version: 2 },
      { row: { user_type: 'employee', permissions: '["bookings.checkout"]', active: 1, credentials_version: 1 }, gates: ['payments.discount', 'bookings.checkout'], version: 1 },
    ];
    for (const c of cases) {
      const uuid = await seedAppUser(c.row);
      const guard = buildActorCommitGuard(
        { appUserUuid: uuid, credentialsVersion: c.version },
        c.gates
      );
      const sqlRow = await env.DB.prepare(`SELECT (${guard.sql}) AS ok`)
        .bind(...guard.binds)
        .first<{ ok: number }>();
      if (c.gates.length === 1) {
        const opForGate: Record<string, { entity: string; operation: string; data: Record<string, unknown>; existing?: Record<string, unknown> | null }> = {
          'payments.discount': { entity: 'booking_price_adjustments', operation: 'create', data: {} },
          'payments.void': { entity: 'payment_voids', operation: 'create', data: {} },
          'employees.withdraw': { entity: 'salary_withdrawals', operation: 'create', data: {} },
          'debts.settle': { entity: 'debts', operation: 'update', data: {} },
          'notes.complete': { entity: 'booking_notes', operation: 'update', data: {} },
          'bookings.checkout': { entity: 'bookings', operation: 'update', data: { actual_checkout: '2026-12-24' }, existing: { actual_checkout: null, discount: 0 } },
          'payments.delete': { entity: 'payments', operation: 'delete', data: {} },
          'expenses.delete': { entity: 'expenses', operation: 'delete', data: { expense_kind: 'normal' } },
        };
        const verdict = evaluateActorAccess(
          { ...c.row, deleted_at: null },
          opForGate[c.gates[0]!]!,
          { appUserUuid: uuid, credentialsVersion: c.version }
        );
        expect(Number(sqlRow!.ok) === 1).toBe(verdict.ok);
      }
    }
    // متعددة البوابات: خصم+مغادرة بلا خصم = رفض ولو وُجدت المغادرة.
    const uuid = await seedAppUser({
      permissions: '["bookings.checkout"]',
      credentials_version: 1,
    });
    const guard = buildActorCommitGuard(
      { appUserUuid: uuid, credentialsVersion: 1 },
      ['payments.discount', 'bookings.checkout']
    );
    const sqlRow = await env.DB.prepare(`SELECT (${guard.sql}) AS ok`)
      .bind(...guard.binds)
      .first<{ ok: number }>();
    expect(Number(sqlRow!.ok)).toBe(0);
  });
});

describe('actor gate rules (unit, catalog parity)', () => {
  const row = (overrides: Record<string, unknown> = {}) => ({
    user_type: 'employee',
    permissions: '[]',
    active: 1,
    deleted_at: null,
    ...overrides,
  });
  const op = (entity: string, operation: string, extra: Record<string, unknown> = {}) => ({
    entity,
    operation,
    data: {},
    ...extra,
  });

  it('permissions parse from JSON text, comma list, and actual list', () => {
    expect(parseActorPermissions('["a","b"]')).toEqual(['a', 'b']);
    expect(parseActorPermissions('a, b ,c')).toEqual(['a', 'b', 'c']);
    expect(parseActorPermissions(['a', ' b '])).toEqual(['a', 'b']);
    expect(parseActorPermissions('["broken')).toEqual([]);
    expect(parseActorPermissions(null)).toEqual([]);
  });

  it('actor shape: absent/null pass, malformed fails', () => {
    expect(validateActorShape(undefined)).toBeNull();
    expect(validateActorShape(null)).toBeNull();
    expect(validateActorShape({ appUserUuid: '00000000-0000-4000-8000-000000000001', credentialsVersion: 0 })).toBeNull();
    // الهوية هي app_users.local_uuid كما هي في D1 — هوية إرثية غير UUID شكلها سليم.
    expect(validateActorShape({ appUserUuid: 'user_1', credentialsVersion: 0 })).toBeNull();
    expect(validateActorShape({ appUserUuid: 'u', credentialsVersion: 0 })).toBeNull();
    expect(validateActorShape({ appUserUuid: 'user\u00001', credentialsVersion: 0 })).not.toBeNull();
    expect(validateActorShape({ appUserUuid: 'u'.repeat(257), credentialsVersion: 0 })).not.toBeNull();
    expect(validateActorShape({ appUserUuid: '00000000-0000-4000-8000-000000000001', credentialsVersion: 1.5 })).not.toBeNull();
    expect(validateActorShape([])).not.toBeNull();
  });

  it('gate scope per entity/operation matches the contract', () => {
    expect(actorGateForOperation(op('booking_price_adjustments', 'delete'))).toBe('payments.discount');
    expect(actorGateForOperation(op('payment_voids', 'create'))).toBe('payments.void');
    expect(actorGateForOperation(op('payment_voids', 'delete'))).toBe('payments.void');
    expect(actorGateForOperation(op('salary_withdrawals', 'update'))).toBe('employees.withdraw');
    expect(actorGateForOperation(op('debts', 'update'))).toBe('debts.settle');
    expect(actorGateForOperation(op('debts', 'create'))).toBe('debts.create');
    expect(
      actorGatesForOperation(op('debts', 'create', { data: { is_settled: 1 } }))
    ).toEqual(['debts.create', 'debts.settle']);
    expect(actorGateForOperation(op('payments', 'delete'))).toBe('payments.delete');
    expect(actorGateForOperation(op('expenses', 'delete'))).toBe('expenses.delete');
    expect(
      actorGateForOperation(
        op('expenses', 'create', { data: { expense_type: 'رواتب' } })
      )
    ).toBe('employees.withdraw');
    expect(
      actorGateForOperation(op('shift_notes', 'create', { data: { is_read: 1 } }))
    ).toBe('notes.complete');
    // خصم ومغادرة معاً: بوابتان لا واحدة.
    expect(
      actorGatesForOperation(
        op('bookings', 'update', {
          data: { discount: 100, actual_checkout: '2026-12-24' },
          existing: { discount: 0, actual_checkout: null },
        })
      )
    ).toEqual(['payments.discount', 'bookings.checkout']);
    expect(actorGateForOperation(op('booking_notes', 'update'))).toBe('notes.complete');
    // مغادرة: انتقال فعلي من base فارغ فقط؛ بلا base لا فحص خاص.
    expect(
      actorGateForOperation(
        op('bookings', 'update', {
          data: { actual_checkout: '2026-12-24' },
          base: { actual_checkout: null },
        })
      )
    ).toBe('bookings.checkout');
    expect(
      actorGateForOperation(op('bookings', 'update', { data: { actual_checkout: '2026-12-24' } }))
    ).toBeNull();
    expect(
      actorGateForOperation(
        op('bookings', 'update', {
          data: { actual_checkout: '2026-12-24' },
          base: { actual_checkout: '2026-12-23' },
        })
      )
    ).toBeNull();
  });

  it('manager discounts without a key (Android parity); supervisor does not', () => {
    const manager = row({ user_type: 'manager', permissions: '["payments","employees"]' });
    expect(evaluateActorAccess(manager, op('booking_price_adjustments', 'create')).ok).toBe(true);
    const supervisor = row({ user_type: 'supervisor', permissions: '["payments"]' });
    expect(evaluateActorAccess(supervisor, op('booking_price_adjustments', 'create')).ok).toBe(false);
    expect(evaluateActorAccess(manager, op('salary_withdrawals', 'create')).ok).toBe(false);
    expect(evaluateActorAccess(manager, op('payment_voids', 'create')).ok).toBe(true);
  });

  it('debts settle: explicit keys, or managerial with module entry only', () => {
    const settle = op('debts', 'update');
    expect(evaluateActorAccess(row({ permissions: '["debts.settle"]' }), settle).ok).toBe(true);
    expect(evaluateActorAccess(row({ permissions: '["debts.update"]' }), settle).ok).toBe(true);
    expect(
      evaluateActorAccess(row({ user_type: 'supervisor', permissions: '["debts"]' }), settle).ok
    ).toBe(true);
    // دور إداري بلا دخول وحدة، ومفتاح وحدة وحده لغير الإداري: لا سداد.
    expect(evaluateActorAccess(row({ user_type: 'manager', permissions: '[]' }), settle).ok).toBe(false);
    expect(evaluateActorAccess(row({ permissions: '["debts","debts.view"]' }), settle).ok).toBe(false);
  });

  it('notes complete and bookings checkout mirror canPerform update', () => {
    const complete = op('booking_notes', 'update');
    expect(evaluateActorAccess(row({ permissions: '["notes.complete"]' }), complete).ok).toBe(true);
    expect(evaluateActorAccess(row({ permissions: '["notes.update"]' }), complete).ok).toBe(true);
    expect(evaluateActorAccess(row({ permissions: '["notes"]' }), complete).ok).toBe(false);

    const checkout = op('bookings', 'update', {
      data: { actual_checkout: '2026-12-24' },
      base: { actual_checkout: '' },
    });
    expect(evaluateActorAccess(row({ permissions: '["bookings.checkout"]' }), checkout).ok).toBe(true);
    expect(evaluateActorAccess(row({ permissions: '["bookings.update"]' }), checkout).ok).toBe(true);
    // دور إداري مع دخول الوحدة يملك bookings.update فعلياً فيمر،
    // وبلا دخول وحدة لا يمر.
    expect(
      evaluateActorAccess(row({ user_type: 'manager', permissions: '["bookings"]' }), checkout).ok
    ).toBe(true);
    expect(
      evaluateActorAccess(row({ user_type: 'manager', permissions: '[]' }), checkout).ok
    ).toBe(false);
  });
});
