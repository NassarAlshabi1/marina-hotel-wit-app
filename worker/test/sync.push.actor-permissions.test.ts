// ═══════════════════════════════════════════════════════════════
//  sync.push.actor-permissions.test.ts — فحص actor خادمياً
//
//  عملية push تحمل actor اختيارياً (منشئها البشري على الجهاز)؛
//  الخادم يعيد فحص حسابه بحالته الحالية في D1 قبل التنفيذ الذري:
//  غائب/محذوف/معطّل أو عملية حساسة سُحبت صلاحيتها أثناء الأوفلاين
//  → success:false + status:'permission_revoked' بلا كتابة. غياب
//  actor = السلوك الحالي، وإعادة تشغيل عملية ملتزمة بالمفتاح
//  نفسه تعيد نتيجتها ولو سُحبت الصلاحية بعدها، واختلاف
//  credentialsVersion وحده لا يرفض ما دامت الصلاحية باقية.
// ═══════════════════════════════════════════════════════════════

import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import {
  actorGateForOperation,
  evaluateActorAccess,
  parseActorPermissions,
  validateActorShape,
} from '../src/actor-access';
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
      booking_local_uuid: uniqueUuid('booking'),
      adjustment_type: 0,
      adjustment_mode: 'per_night',
      amount: 5000,
      effective_hotel_day: '2026-12-24',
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
    const userUuid = await seedAppUser({
      permissions: '["payments","payments.discount"]',
      credentials_version: 3,
    });

    // قبل السحب: الخصم يمر.
    const before = discountOp(actorOf(userUuid, 3));
    expect((await push(auth, [before.op])).summary.success).toBe(1);

    // السحب في D1 (الصلاحية تُنزع والنسخة تتقدم) بينما الجهاز أوفلاين.
    await env.DB.prepare(
      'UPDATE app_users SET permissions = ?, credentials_version = 4 WHERE local_uuid = ?'
    )
      .bind('["payments"]', userUuid)
      .run();

    // عملية أُنشئت بالنسخة القديمة تصل بعد إعادة الاتصال → رفض بلا كتابة.
    const after = discountOp(actorOf(userUuid, 3));
    const body = await push(auth, [after.op]);
    expect(body.results[0].success).toBe(false);
    expect(body.results[0].status).toBe('permission_revoked');
    expect(body.results[0].error).toContain('payments.discount');
    expect(await rowOf('booking_price_adjustments', after.localUuid)).toBeNull();
  });

  it('discount is accepted while the key remains, even if credentialsVersion moved on', async () => {
    const auth = await adminAuthHeader();
    // كلمة المرور تغيّرت (النسخة 5) والمفتاح باقٍ؛ العملية تحمل النسخة 2.
    const userUuid = await seedAppUser({
      permissions: '["payments.discount"]',
      credentials_version: 5,
    });
    const { op, localUuid } = discountOp(actorOf(userUuid, 2));

    const body = await push(auth, [op]);

    expect(body.summary.success).toBe(1);
    expect(await rowOf('booking_price_adjustments', localUuid)).not.toBeNull();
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
      permissions: '["payments.discount"]',
      credentials_version: 1,
    });
    const { op, localUuid } = discountOp(actorOf(userUuid, 1));
    expect((await push(auth, [op])).summary.success).toBe(1);

    // سحب كامل بعد الالتزام: تعطيل + نزع المفتاح.
    await env.DB.prepare(
      'UPDATE app_users SET permissions = ?, active = 0, credentials_version = 2 WHERE local_uuid = ?'
    )
      .bind('[]', userUuid)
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
    expect(validateActorShape({ appUserUuid: 'u', credentialsVersion: 0 })).toBeNull();
    expect(validateActorShape({ appUserUuid: 'u', credentialsVersion: 1.5 })).not.toBeNull();
    expect(validateActorShape([])).not.toBeNull();
  });

  it('gate scope per entity/operation matches the contract', () => {
    expect(actorGateForOperation(op('booking_price_adjustments', 'delete'))).toBe('payments.discount');
    expect(actorGateForOperation(op('payment_voids', 'create'))).toBe('payments.void');
    expect(actorGateForOperation(op('payment_voids', 'delete'))).toBeNull();
    expect(actorGateForOperation(op('salary_withdrawals', 'update'))).toBe('employees.withdraw');
    expect(actorGateForOperation(op('debts', 'update'))).toBe('debts.settle');
    expect(actorGateForOperation(op('debts', 'create'))).toBeNull();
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

  it('managerial role alone does not grant discount/withdraw, but grants void', () => {
    const manager = row({ user_type: 'manager', permissions: '["payments","employees"]' });
    expect(evaluateActorAccess(manager, op('booking_price_adjustments', 'create')).ok).toBe(false);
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
