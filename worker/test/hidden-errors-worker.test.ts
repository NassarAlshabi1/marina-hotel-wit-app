// ═══════════════════════════════════════════════════════════════
//  hidden-errors-worker.test.ts — بنود Worker من الأخطاء الخفية
//  (2026-12-19): ختم قبر الحذف، تصفير علم الربط، الإحياء الآمن،
//  حراس انتقال النتائج بلا كتابة، بصمة idempotency، انجراف
//  sync_clock، مساواة الساعات، دمج *_id/deleted_at، مساواة دقيقة،
//  إعادة الصف عند الإسقاط، إعادة فحص التوكن، تشديد الأدوار،
//  تحقق vectorClock/المتداخل، منع أجهزة CI، كاش الحجوزات.
// ═══════════════════════════════════════════════════════════════

import { env, SELF } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import {
  Database,
  isSubstantiveField,
  mergeValuesEqual,
  planThreeWayMerge,
} from '../src/database';
import {
  adminAuthHeader,
  pushOp,
  pushOperations,
  resetDb,
  roomPayload,
  uniqueUuid,
  type PushResponseBody,
} from './helpers';

beforeEach(async () => {
  await resetDb();
});

async function roleAuthHeader(role: 'manager' | 'staff'): Promise<string> {
  const auth = await adminAuthHeader();
  const res = await SELF.fetch('https://example.com/api/auth/register', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Authorization: auth },
    body: JSON.stringify({
      username: `${role}-${uniqueUuid('u')}`,
      password: 'role-pw-123456',
      role,
    }),
  });
  expect(res.status).toBe(201);
  return `Bearer ${((await res.json()) as { token: string }).token}`;
}

async function roomRow(localUuid: string): Promise<Record<string, unknown>> {
  const row = await env.DB.prepare('SELECT * FROM rooms WHERE local_uuid = ?')
    .bind(localUuid)
    .first<Record<string, unknown>>();
  expect(row).not.toBeNull();
  return row!;
}

async function createRoom(
  auth: string,
  overrides: Record<string, unknown> = {},
  opOverrides: Record<string, unknown> = {}
): Promise<Record<string, unknown>> {
  const payload = roomPayload(overrides);
  const res = await pushOperations(auth, [
    pushOp('rooms', 'create', payload, opOverrides),
  ]);
  const body = (await res.json()) as PushResponseBody;
  expect(body.summary.success).toBe(1);
  return payload;
}

async function pushOne(
  auth: string,
  op: Record<string, unknown>
): Promise<PushResponseBody['results'][number]> {
  const res = await pushOperations(auth, [op]);
  const body = (await res.json()) as PushResponseBody;
  return body.results[0];
}

describe('بند 1+5: tombstone stamp and safe resurrection', () => {
  it('delete stamps deleter device and merged clock; newer update revives', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100 });
    const uuid = p.local_uuid as string;
    const created = await roomRow(uuid);

    const del = await pushOne(
      auth,
      pushOp('rooms', 'delete', { local_uuid: uuid }, {
        vectorClock: '{"device-B":2}',
        updatedAt: (created.updated_at as number) + 100,
        deviceId: 'device-B',
      })
    );
    expect(del.status).toBe('deleted');
    const tomb = await roomRow(uuid);
    expect(tomb.deleted_at).not.toBeNull();
    expect(tomb.device_id).toBe('device-B');
    expect(JSON.parse(tomb.vector_clock as string)).toEqual({ 'device-A': 1, 'device-B': 2 });

    const revive = await pushOne(
      auth,
      pushOp('rooms', 'update', { ...p, price: 555 }, {
        vectorClock: '{"device-A":1,"device-B":3}',
        updatedAt: (tomb.updated_at as number) + 100,
        deviceId: 'device-B',
      })
    );
    expect(revive.success).toBe(true);
    expect(revive.status).toBe('revived');
    const alive = await roomRow(uuid);
    expect(alive.deleted_at).toBeNull();
    expect(alive.price).toBe(555);
  });

  it('stale update on tombstone stays deleted; stale create does not revive', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100 });
    const uuid = p.local_uuid as string;
    const created = await roomRow(uuid);
    await pushOne(
      auth,
      pushOp('rooms', 'delete', { local_uuid: uuid }, {
        vectorClock: '{"device-B":2}',
        updatedAt: (created.updated_at as number) + 100,
        deviceId: 'device-B',
      })
    );
    const tomb = await roomRow(uuid);
    const stale = await pushOne(
      auth,
      pushOp('rooms', 'update', { ...p, price: 1 }, {
        vectorClock: '{"device-B":1}',
        updatedAt: (tomb.updated_at as number) - 10_000,
        deviceId: 'device-A',
      })
    );
    expect(stale.status).toBe('deleted');
    expect((await roomRow(uuid)).deleted_at).not.toBeNull();

    const staleCreate = await pushOne(
      auth,
      pushOp('rooms', 'create', { ...p, price: 2 }, {
        vectorClock: '{"device-B":1}',
        updatedAt: (tomb.updated_at as number) - 10_000,
        deviceId: 'device-A',
      })
    );
    expect(staleCreate.status).toBe('duplicate');
    expect((await roomRow(uuid)).deleted_at).not.toBeNull();
  });

  it('newer create on a live row applies instead of duplicate freeze', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100 });
    const uuid = p.local_uuid as string;
    const created = await roomRow(uuid);
    const again = await pushOne(
      auth,
      pushOp('rooms', 'create', { ...p, price: 321 }, {
        vectorClock: '{"device-A":5}',
        updatedAt: (created.updated_at as number) + 100,
        deviceId: 'device-A',
      })
    );
    expect(again.success).toBe(true);
    expect(again.status).toBeUndefined();
    expect((await roomRow(uuid)).price).toBe(321);
  });
});

describe('بند 2: employee_link_cleared resets on relink', () => {
  it('clear then relink returns flag to 0 server-side', async () => {
    const db = new Database(env.DB);
    await db.createRecord('employees', {
      local_uuid: 'emp-9', name: 'ali', basic_salary: 1000,
      position: 'موظف', hire_date: '2026-01-01', status: 'active',
    }, 'A');
    await db.createRecord('expenses', {
      local_uuid: 'exp-9', expense_type: 'رواتب', description: 'راتب',
      amount: 100, date: '2026-10-01', employee_uuid: 'emp-9',
      expense_kind: 'salary_withdrawal',
    }, 'A');
    const cleared = await db.updateRecord('expenses', 'exp-9',
      { clear_employee_link: 1 }, '{"A":2}', 'A');
    expect(cleared.employee_link_cleared).toBe(1);
    const relinked = await db.updateRecord('expenses', 'exp-9',
      { employee_uuid: 'emp-9' }, '{"A":3}', 'A');
    expect(relinked.employee_link_cleared).toBe(0);
    expect(relinked.employee_uuid).toBe('emp-9');
  });
});

describe('بند 7: idempotency bound to payload', () => {
  it('same key + same payload replays; same key + new edit is a conflict', async () => {
    const auth = await adminAuthHeader();
    const p = roomPayload({ price: 100 });
    const key = uniqueUuid('idem');
    const op = pushOp('rooms', 'create', p, { idempotencyKey: key });
    expect((await pushOne(auth, op)).success).toBe(true);
    const replay = await pushOne(auth, op);
    expect(replay.success).toBe(true);
    expect(replay.skipped).toBe(true);
    const clash = await pushOne(
      auth,
      pushOp('rooms', 'create', { ...p, price: 999 }, { idempotencyKey: key })
    );
    expect(clash.success).toBe(false);
    expect(clash.status).toBe('conflict');
    expect((await roomRow(p.local_uuid as string)).price).toBe(100);
  });
});

describe('بند 9: sync_clock drift (wasted allocations removed)', () => {
  it('replay and no-write results do not burn sync_clock seconds', async () => {
    const auth = await adminAuthHeader();
    const p = roomPayload({ price: 100 });
    const op = pushOp('rooms', 'create', p);
    expect((await pushOne(auth, op)).success).toBe(true);
    const clock = async () =>
      (await env.DB.prepare('SELECT last_ts FROM sync_clock WHERE id = 1')
        .first<{ last_ts: number }>())!.last_ts;
    const before = await clock();
    // إعادة تشغيل مطابقة: رد مبكر بلا تخطيط/تخصيص.
    expect((await pushOne(auth, op)).skipped).toBe(true);
    expect(await clock()).toBe(before);
    // duplicate قديم بلا كتابة: لا تخصيص أيضاً.
    const dup = await pushOne(
      auth,
      pushOp('rooms', 'create', { ...p, price: 1 }, { updatedAt: 1 })
    );
    expect(dup.status).toBe('duplicate');
    expect(await clock()).toBe(before);
  });
});

describe('بند 10: equal vector clock stale incoming loses', () => {
  it('superseded + equal_clock_stale conflict, server value kept', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100 }, {
      vectorClock: '{"device-A":1}',
    });
    const uuid = p.local_uuid as string;
    const created = await roomRow(uuid);
    const stale = await pushOne(
      auth,
      pushOp('rooms', 'update', { ...p, price: 1, version: 1 }, {
        vectorClock: '{"device-A":1}',
        updatedAt: (created.updated_at as number) - 10_000,
        deviceId: 'device-A',
      })
    );
    expect(stale.status).toBe('superseded');
    expect((await roomRow(uuid)).price).toBe(100);
    const conflicts = await env.DB.prepare(
      'SELECT resolution, device_id FROM sync_conflicts WHERE entity_id = ?'
    ).bind(uuid).all<{ resolution: string; device_id: string }>();
    expect(conflicts.results).toEqual([
      { resolution: 'equal_clock_stale', device_id: 'device-A' },
    ]);
  });
});

describe('بند 11+12: merge field scope and exact equality', () => {
  it('employee_id/national_id are substantive; numeric links are not', () => {
    expect(isSubstantiveField('employee_id')).toBe(true);
    expect(isSubstantiveField('national_id')).toBe(true);
    expect(isSubstantiveField('booking_id')).toBe(false);
    expect(isSubstantiveField('deleted_at')).toBe(false);
  });

  it('deleted_at never passes the merge path', () => {
    const plan = planThreeWayMerge(
      { price: 100, deleted_at: null },
      { price: 120, deleted_at: 123, booking_id: 7 },
      { price: 100 }
    );
    expect(plan.data.deleted_at).toBeUndefined();
    expect(plan.data.booking_id).toBeUndefined();
    expect(plan.appliedFields).toContain('price');
  });

  it('exact equality: "" != null, "00123" != 123, spaces matter, null clear stays', () => {
    expect(mergeValuesEqual('', null)).toBe(false);
    expect(mergeValuesEqual('00123', 123)).toBe(false);
    expect(mergeValuesEqual('00123', '123')).toBe(false);
    expect(mergeValuesEqual(' x ', 'x')).toBe(false);
    expect(mergeValuesEqual(null, undefined)).toBe(true);
    expect(mergeValuesEqual(100, 100)).toBe(true);
    expect(mergeValuesEqual(true, 1)).toBe(true);
  });
});

describe('بند 13: dropped fields return the stored record', () => {
  it('create with unknown field reports dropped_fields + record', async () => {
    const auth = await adminAuthHeader();
    const p = roomPayload({ no_such_column_xyz: 'x' });
    const result = await pushOne(auth, pushOp('rooms', 'create', p));
    expect(result.success).toBe(true);
    expect(result.dropped_fields).toContain('no_such_column_xyz');
    expect(result.record?.local_uuid).toBe(p.local_uuid);
    expect(result.record?.no_such_column_xyz).toBeUndefined();
  });
});

describe('بند 16: token recheck', () => {
  it('demotion and deletion cut existing tokens; healthy session retained', async () => {
    const staff = await roleAuthHeader('staff');
    const okRes = await SELF.fetch('https://example.com/api/health/d1', {
      headers: { Authorization: staff },
    });
    expect(okRes.status).toBe(200);
    // خفض/حذف مباشر في القاعدة يسري على التوكن القائم فوراً.
    await env.DB.prepare(
      "UPDATE users SET deleted_at = unixepoch() WHERE role = 'staff'"
    ).run();
    const cut = await SELF.fetch('https://example.com/api/health/d1', {
      headers: { Authorization: staff },
    });
    expect(cut.status).toBe(401);
  });

  it('role is read from DB, not the token claim', async () => {
    const manager = await roleAuthHeader('manager');
    await env.DB.prepare(
      "UPDATE users SET role = 'staff' WHERE role = 'manager'"
    ).run();
    const res = await SELF.fetch('https://example.com/api/stats', {
      headers: { Authorization: manager },
    });
    expect(res.status).toBe(403);
  });
});

describe('متوسطة: role tightening + validation + CI devices', () => {
  it('staff cannot pull guest_infos/cash/blacklist; manager can', async () => {
    const staff = await roleAuthHeader('staff');
    const manager = await roleAuthHeader('manager');
    for (const entity of ['guest_infos', 'cash_transactions', 'blacklist']) {
      const res = await SELF.fetch(
        `https://example.com/api/sync/pull?entity=${entity}`,
        { headers: { Authorization: staff } }
      );
      expect(res.status).toBe(403);
      const mgr = await SELF.fetch(
        `https://example.com/api/sync/pull?entity=${entity}`,
        { headers: { Authorization: manager } }
      );
      expect(mgr.status).toBe(200);
    }
  });

  it('staff cannot lock sync; manager can list locks', async () => {
    const staff = await roleAuthHeader('staff');
    const manager = await roleAuthHeader('manager');
    const lock = await SELF.fetch('https://example.com/api/sync/lock', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: staff },
      body: JSON.stringify({ entity: 'rooms', deviceId: 'x' }),
    });
    expect(lock.status).toBe(403);
    const list = await SELF.fetch('https://example.com/api/sync/locks', {
      headers: { Authorization: manager },
    });
    expect(list.status).toBe(200);
  });

  it('invalid vectorClock types and nested data values are validation_error', async () => {
    const auth = await adminAuthHeader();
    const badVc = await pushOne(
      auth,
      pushOp('rooms', 'create', roomPayload(), {
        vectorClock: '{"device-A":"3"}',
      })
    );
    expect(badVc.status).toBe('validation_error');
    const nested = await pushOne(
      auth,
      pushOp('rooms', 'create', roomPayload({ notes: { a: 1 } }))
    );
    expect(nested.status).toBe('validation_error');
  });

  it('emulator/robolectric devices cannot register', async () => {
    const auth = await adminAuthHeader();
    const res = await SELF.fetch('https://example.com/api/devices/register', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: auth },
      body: JSON.stringify({
        deviceId: 'robolectric-device-1',
        deviceName: 'sdk_gphone64_arm64',
        platform: 'android',
      }),
    });
    expect(res.status).toBe(403);
    const rows = await env.DB.prepare('SELECT * FROM devices').all();
    expect(rows.results).toHaveLength(0);
  });

  it('create preserves incoming version as tie-breaker', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { version: 7 });
    expect((await roomRow(p.local_uuid as string)).version).toBe(7);
  });
});

describe('كاش الحجوزات: dry-run default, apply on confirm', () => {
  it('reports mismatch without writing, then applies whole-riyal total', async () => {
    const auth = await adminAuthHeader();
    const bookingUuid = uniqueUuid('booking');
    await env.DB.prepare(
      `INSERT INTO bookings (local_uuid, room_number, guest_name, guest_phone,
         guest_nationality, checkin_date, status, total_due_cached,
         total_paid_cached, created_at, updated_at, last_modified, version,
         device_id)
       VALUES (?, '103', 'g', '1', 'y', '2026-12-01', 'checked_in', 1000,
               751000, 1, 1, 1, 3, 'device-A')`
    ).bind(bookingUuid).run();
    for (const amount of [700_000, 67_000]) {
      await env.DB.prepare(
        `INSERT INTO payments (local_uuid, amount, payment_date,
           payment_method, revenue_type, booking_uuid_cache, is_voided,
           is_pending_balance, created_at, updated_at, last_modified)
         VALUES (?, ?, '2026-12-02', 'cash', 'room', ?, 0, 0, 1, 1, 1)`
      ).bind(uniqueUuid('pay'), amount, bookingUuid).run();
    }
    const dry = await SELF.fetch(
      'https://example.com/api/admin/bookings/recompute-paid-cache',
      {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Authorization: auth },
        body: JSON.stringify({}),
      }
    );
    const dryBody = (await dry.json()) as {
      dryRun: boolean; mismatched: number; updated: number;
      diffs: Array<{ computed: number }>;
    };
    expect(dryBody.dryRun).toBe(true);
    expect(dryBody.mismatched).toBe(1);
    expect(dryBody.diffs[0].computed).toBe(767_000);
    const before = await env.DB.prepare(
      'SELECT total_paid_cached FROM bookings WHERE local_uuid = ?'
    ).bind(bookingUuid).first<{ total_paid_cached: number }>();
    expect(before?.total_paid_cached).toBe(751_000);

    const applied = await SELF.fetch(
      'https://example.com/api/admin/bookings/recompute-paid-cache',
      {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Authorization: auth },
        body: JSON.stringify({ confirm: true }),
      }
    );
    const appliedBody = (await applied.json()) as { updated: number };
    expect(appliedBody.updated).toBe(1);
    const after = await env.DB.prepare(
      'SELECT total_paid_cached, version FROM bookings WHERE local_uuid = ?'
    ).bind(bookingUuid).first<{ total_paid_cached: number; version: number }>();
    expect(after?.total_paid_cached).toBe(767_000);
    expect(after?.version).toBe(4);
  });
});

describe('بند 6: no-write results carry a transition guard', () => {
  function racingDb(winner: () => Promise<void>): D1Database {
    let fired = false;
    return new Proxy(env.DB, {
      get(target, prop) {
        if (prop === 'batch') {
          return async (statements: D1PreparedStatement[]) => {
            if (!fired) {
              fired = true;
              await winner();
            }
            return target.batch(statements);
          };
        }
        const value = Reflect.get(target, prop, target);
        return typeof value === 'function' ? value.bind(target) : value;
      },
    }) as D1Database;
  }

  it('superseded planned on a stale row replans against the racing winner', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100 }, {
      vectorClock: '{"device-A":1}',
    });
    const uuid = p.local_uuid as string;
    const created = await roomRow(uuid);
    // الفائز يحدّث الصف لحظة التزام الخاسر (بين تخطيطه والتزامه).
    const loserDb = new Database(
      racingDb(async () => {
        await env.DB.prepare(
          'UPDATE rooms SET price = 999, version = 2, updated_at = ? WHERE local_uuid = ?'
        )
          .bind((created.updated_at as number) + 500, uuid)
          .run();
      })
    );
    const result = await loserDb.executeOperationAtomically(
      {
        idempotencyKey: uniqueUuid('idem'),
        entity: 'rooms',
        operation: 'update',
        data: { ...p, price: 1, version: 1 },
        vectorClock: '{"device-A":1}',
        updatedAt: (created.updated_at as number) - 10_000,
      },
      'device-A'
    );
    expect(result.kind).toBe('applied');
    const response = (result as { response: Record<string, unknown> }).response;
    expect(response.status).toBe('superseded');
    // الرد يحمل صف الفائز لا الصف القديم الذي خُطط عليه أولاً.
    expect(
      (response.record as Record<string, unknown>).price
    ).toBe(999);
    expect((await roomRow(uuid)).price).toBe(999);
    const conflicts = await env.DB.prepare(
      'SELECT resolution FROM sync_conflicts WHERE entity_id = ?'
    ).bind(uuid).all<{ resolution: string }>();
    expect(conflicts.results).toHaveLength(1);
  });
});
