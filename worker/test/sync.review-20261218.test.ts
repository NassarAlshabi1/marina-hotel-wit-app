// ═══════════════════════════════════════════════════════════════
//  sync.review-20261218.test.ts — بنود Worker الحرجة/العالية من
//  مراجعة 2026-12-18 (قسم المزامنة):
//   1) حارس نسخة ملوثة (rooms version=1e12): تحديث وحذف يصلان D1.
//   2) اعتماد نسخة الخادم: superseded/merged/duplicate/lost_race
//      تحمل server_record الفائز (وإعادة التشغيل تحمله أيضاً).
//   4) عزل أدوار خادمي: مصفوفة دور×كيان×عملية، حجب الاعتمادات،
//      migrate/tokens/app_users لمدير/مشرف فقط.
//   6) حذف مشروط بالحداثة كالتحديث + حذف محذوف نجاح deleted صريح.
//   9) نقطة جلب صف التسوية record?entity=&local_uuid=.
// ═══════════════════════════════════════════════════════════════

import { env, SELF } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { Database } from '../src/database';
import {
  adminAuthHeader,
  pull,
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
      password: 'role-pw-123',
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
  overrides: Record<string, unknown> = {}
): Promise<Record<string, unknown>> {
  const payload = roomPayload(overrides);
  const res = await pushOperations(auth, [pushOp('rooms', 'create', payload)]);
  expect(((await res.json()) as PushResponseBody).summary.success).toBe(1);
  return payload;
}

/** تعديل خادمي متسلسل نظيف من جهاز آخر (ساعة مهيمنة، طابع لاحق). */
async function serverEdit(
  auth: string,
  payload: Record<string, unknown>,
  changes: Record<string, unknown>
): Promise<Record<string, unknown>> {
  const server = await roomRow(payload.local_uuid as string);
  const res = await pushOperations(auth, [
    pushOp('rooms', 'update', { ...payload, ...changes }, {
      vectorClock: '{"device-A":1,"device-B":1}',
      updatedAt: (server.updated_at as number) + 100,
      deviceId: 'device-B',
    }),
  ]);
  expect(((await res.json()) as PushResponseBody).summary.success).toBe(1);
  return roomRow(payload.local_uuid as string);
}

async function conflictResolutions(localUuid: string): Promise<string[]> {
  const rows = await env.DB.prepare(
    'SELECT resolution FROM sync_conflicts WHERE entity_id = ? ORDER BY id'
  )
    .bind(localUuid)
    .all<{ resolution: string }>();
  return rows.results.map((r) => r.resolution);
}

// ─── بند 1: حارس النسخة الملوثة ──────────────────────────────

describe('بند 1: polluted version guard (rooms 1e12)', () => {
  async function seedPollutedRoom(): Promise<string> {
    const localUuid = uniqueUuid('polluted');
    await env.DB.prepare(
      `INSERT INTO rooms (local_uuid, room_number, type, price, status,
         created_at, updated_at, last_modified, version, vector_clock, device_id)
       VALUES (?, ?, 'double', 100, 'available', 1700000000, 1700000000,
         1700000000, 1000000000000, '{"device-A":1}', 'device-A')`
    )
      .bind(localUuid, `P-${Math.floor(Math.random() * 100000)}`)
      .run();
    return localUuid;
  }

  it('update reaches D1 and heals version to sanitize+1 (not lost_race)', async () => {
    const auth = await adminAuthHeader();
    const localUuid = await seedPollutedRoom();
    const res = await pushOperations(auth, [
      pushOp(
        'rooms',
        'update',
        { local_uuid: localUuid, price: 777, status: 'occupied' },
        { vectorClock: '{"device-A":2}', updatedAt: 1700000100 }
      ),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].status).toBeUndefined();
    const row = await roomRow(localUuid);
    expect(row.price).toBe(777);
    expect(row.status).toBe('occupied');
    expect(row.version).toBe(1_000_001); // sanitize يثبّت عند السقف لا يصفّر (كاسر التعادل)
  });

  it('delete reaches D1 and heals version to sanitize+1', async () => {
    const auth = await adminAuthHeader();
    const localUuid = await seedPollutedRoom();
    const res = await pushOperations(auth, [
      pushOp(
        'rooms',
        'delete',
        { local_uuid: localUuid },
        { vectorClock: '{"device-A":2}', updatedAt: 1700000100 }
      ),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].status).toBe('deleted');
    expect(body.results[0].deleted).toBe(true);
    const row = await roomRow(localUuid);
    expect(row.deleted_at).not.toBeNull();
    expect(row.version).toBe(1_000_001);
  });
});

// ─── بند 2: اعتماد نسخة الخادم ───────────────────────────────

describe('بند 2: server row adoption (record + superseded)', () => {
  it('LWW rejection is explicit superseded with the winning row, replay included', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, {
      price: 100,
      vector_clock: '{"device-A":3}',
    });
    const server = await roomRow(p.local_uuid as string);
    const op = pushOp('rooms', 'update', { ...p, price: 999 }, {
      vectorClock: '{"device-B":2}',
      updatedAt: (server.updated_at as number) - 1000,
      deviceId: 'device-B',
    });
    const body = (await (await pushOperations(auth, [op])).json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].status).toBe('superseded');
    expect(body.results[0].superseded).toBe(true);
    expect(body.results[0].record?.price).toBe(100);
    expect(body.results[0].server_record?.price).toBe(100);
    expect(body.results[0].record?.local_uuid).toBe(p.local_uuid);
    expect(body.results[0].record?._entity).toBe('rooms');
    expect((await roomRow(p.local_uuid as string)).price).toBe(100);

    const replay = (await (await pushOperations(auth, [op])).json()) as PushResponseBody;
    expect(replay.results[0].skipped).toBe(true);
    expect(replay.results[0].status).toBe('superseded');
    expect(replay.results[0].record?.price).toBe(100);
  });

  it('merged noop carries the server row (no write, no stamp move)', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100, status: 'available' });
    const afterServer = await serverEdit(auth, p, { status: 'occupied' });
    const body = (await (
      await pushOperations(auth, [
        pushOp('rooms', 'update', { ...p }, { base: { ...p } }),
      ])
    ).json()) as PushResponseBody;
    expect(body.results[0].status).toBe('merged');
    expect(body.results[0].record?.status).toBe('occupied');
    expect(body.results[0].record?.version).toBe(afterServer.version);
  });

  it('partial merge carries the post-merge row (server-kept + applied)', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100, type: 'double' });
    await serverEdit(auth, p, { price: 200 });
    const body = (await (
      await pushOperations(auth, [
        pushOp('rooms', 'update', { ...p, price: 300, type: 'suite' }, {
          base: { ...p },
        }),
      ])
    ).json()) as PushResponseBody;
    expect(body.results[0].merge_conflicts).toEqual(['price']);
    expect(body.results[0].record?.price).toBe(200);
    expect(body.results[0].record?.type).toBe('suite');
  });

  it('duplicate create carries the existing row', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100 });
    const body = (await (
      await pushOperations(auth, [
        pushOp('rooms', 'create', { ...p, price: 555 }),
      ])
    ).json()) as PushResponseBody;
    expect(body.results[0].status).toBe('duplicate');
    expect(body.results[0].record?.price).toBe(100);
  });

  it('lost_race carries the winning row', async () => {
    const p = roomPayload({ price: 100 });
    const db = new Database(env.DB);
    const created = await db.executeOperationAtomically(
      {
        idempotencyKey: uniqueUuid('idem'),
        entity: 'rooms',
        operation: 'create',
        data: p,
        vectorClock: '{}',
        updatedAt: 1700000000,
      },
      'device-A'
    );
    expect(created.kind).toBe('applied');
    const localUuid = p.local_uuid as string;
    let fired = false;
    const racing = new Proxy(env.DB, {
      get(target, prop) {
        if (prop === 'batch') {
          return async (statements: D1PreparedStatement[]) => {
            if (!fired) {
              fired = true;
              await env.DB.prepare(
                'UPDATE rooms SET price = 999, version = 2, updated_at = 1900000001 WHERE local_uuid = ?'
              )
                .bind(localUuid)
                .run();
            }
            return target.batch(statements);
          };
        }
        const value = Reflect.get(target, prop, target);
        return typeof value === 'function' ? value.bind(target) : value;
      },
    }) as D1Database;
    const result = await new Database(racing).executeOperationAtomically(
      {
        idempotencyKey: uniqueUuid('idem'),
        entity: 'rooms',
        operation: 'update',
        data: { ...p, price: 250 },
        vectorClock: '{"device-B":1}',
        updatedAt: 2000000000,
      },
      'device-B'
    );
    expect(result.kind).toBe('noop');
    const response = (result as { response: Record<string, unknown> }).response;
    expect(response.status).toBe('lost_race');
    expect(
      (response.record as Record<string, unknown>)?.price
    ).toBe(999);
  });
});

// ─── بند 6: حذف مشروط بالحداثة ───────────────────────────────

describe('بند 6: freshness-guarded delete', () => {
  it('stale offline delete loses to a newer edit: superseded + conflict, row alive', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, {
      price: 100,
      vector_clock: '{"device-A":3}',
    });
    const server = await roomRow(p.local_uuid as string);
    const body = (await (
      await pushOperations(auth, [
        pushOp('rooms', 'delete', { ...p }, {
          vectorClock: '{"device-B":1}',
          updatedAt: (server.updated_at as number) - 1000,
          deviceId: 'device-B',
        }),
      ])
    ).json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].status).toBe('superseded');
    expect(body.results[0].deleted).toBe(false);
    expect(body.results[0].record?.price).toBe(100);
    const row = await roomRow(p.local_uuid as string);
    expect(row.deleted_at).toBeNull();
    expect(await conflictResolutions(p.local_uuid as string)).toEqual([
      'delete_vs_update',
    ]);
  });

  it('concurrent delete with a newer timestamp wins and is recorded', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { vector_clock: '{"device-A":1}' });
    const server = await roomRow(p.local_uuid as string);
    const body = (await (
      await pushOperations(auth, [
        pushOp('rooms', 'delete', { ...p }, {
          vectorClock: '{"device-B":1}',
          updatedAt: (server.updated_at as number) + 1000,
          deviceId: 'device-B',
        }),
      ])
    ).json()) as PushResponseBody;
    expect(body.results[0].status).toBe('deleted');
    expect(body.results[0].deleted).toBe(true);
    expect((await roomRow(p.local_uuid as string)).deleted_at).not.toBeNull();
    expect(await conflictResolutions(p.local_uuid as string)).toEqual([
      'delete_vs_update',
    ]);
  });

  it('deleting an already-deleted row is explicit deleted success, no phantom conflict', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth);
    await pushOperations(auth, [
      pushOp('rooms', 'delete', { local_uuid: p.local_uuid }, { vectorClock: '{"device-A":99}', updatedAt: Math.floor(Date.now() / 1000) + 1000 }),
    ]);
    const tomb = await roomRow(p.local_uuid as string);
    const body = (await (
      await pushOperations(auth, [
        pushOp('rooms', 'delete', { local_uuid: p.local_uuid }),
      ])
    ).json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].status).toBe('deleted');
    expect(body.results[0].deleted).toBe(true);
    expect(body.results[0].record?.deleted_at).toBe(tomb.deleted_at);
    const row = await roomRow(p.local_uuid as string);
    expect(row.version).toBe(tomb.version);
    expect(row.updated_at).toBe(tomb.updated_at);
    expect(await conflictResolutions(p.local_uuid as string)).toEqual([]);
  });

  it('deleting a missing row is explicit deleted success', async () => {
    const auth = await adminAuthHeader();
    const body = (await (
      await pushOperations(auth, [
        pushOp('rooms', 'delete', { local_uuid: uniqueUuid('ghost') }),
      ])
    ).json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].status).toBe('deleted');
    expect(body.results[0].deleted).toBe(true);
  });
});

// ─── بند 4 + 9: عزل الأدوار ونقطة جلب الصف ───────────────────

describe('بند 4/9: role isolation + record endpoint', () => {
  const appUserUuid = 'appuser-00000000-0000-0000-0000-000000000001';

  async function seedSensitiveRows(auth: string): Promise<Record<string, unknown>> {
    const room = await createRoom(auth, { price: 321 });
    await env.DB.prepare(
      `INSERT INTO app_users (local_uuid, username, password, full_name,
         user_type, permissions, active, created_at, updated_at, last_modified,
         version, vector_clock, device_id)
       VALUES (?, 'seeded-user', 'pbkdf2$stored-hash', 'Seeded', 'staff',
         '[]', 1, 1700000000, 1700000000, 1700000000, 1, '{}', 'device-A')`
    )
      .bind(appUserUuid)
      .run();
    await env.DB.prepare(
      `INSERT INTO salary_withdrawals (employee_id, employee_uuid, amount,
         withdraw_date, local_uuid, created_at, updated_at, last_modified,
         version, vector_clock, device_id)
       VALUES (1, 'emp-uuid-1', 5000, '2026-12-01', ?, 1700000000,
         1700000000, 1700000000, 1, '{}', 'device-A')`
    )
      .bind(uniqueUuid('sal'))
      .run();
    return room;
  }

  it('staff pull excludes sensitive entities; explicit sensitive pull is 403; admin keeps synced password, never password_hash', async () => {
    const auth = await adminAuthHeader();
    const room = await seedSensitiveRows(auth);
    const staff = await roleAuthHeader('staff');

    const staffPage = await pull(staff);
    const entities = new Set(staffPage.changes.map((c) => c._entity));
    expect(entities.has('rooms')).toBe(true);
    expect(entities.has('app_users')).toBe(false);
    expect(entities.has('salary_withdrawals')).toBe(false);
    expect(
      staffPage.changes.some((c) => c.local_uuid === room.local_uuid)
    ).toBe(true);

    for (const entity of ['app_users', 'salary_withdrawals', 'audit_logs']) {
      const res = await SELF.fetch(
        `https://example.com/api/sync/pull?entity=${entity}`,
        { headers: { Authorization: staff } }
      );
      expect(res.status).toBe(403);
    }
    const roomsRes = await SELF.fetch(
      'https://example.com/api/sync/pull?entity=rooms',
      { headers: { Authorization: staff } }
    );
    expect(roomsRes.status).toBe(200);

    // خدمة المزامنة مدير: كلمة المرور المتزامنة تصلها لنشر الحسابات
    // للأجهزة (الدخول المحلي)، وpassword_hash لا يغادر أبداً.
    const adminPage = await pull(auth, { entity: 'app_users' });
    const seeded = adminPage.changes.find((c) => c.local_uuid === appUserUuid);
    expect(seeded?.password).toBe('pbkdf2$stored-hash');
    expect(seeded && 'password_hash' in seeded).toBe(false);
  });

  it('staff push of app_users is rejected per-op while operational ops in the same batch apply; manager may push app_users', async () => {
    const auth = await adminAuthHeader();
    await seedSensitiveRows(auth);
    const staff = await roleAuthHeader('staff');
    const plantedUuid = uniqueUuid('planted');
    const room = roomPayload();
    const body = (await (
      await pushOperations(staff, [
        pushOp('app_users', 'create', {
          local_uuid: plantedUuid,
          username: 'planted-admin',
          password: 'x',
          user_type: 'admin',
          created_at: 1700000000,
          updated_at: 1700000000,
        }),
        pushOp('rooms', 'create', room),
      ])
    ).json()) as PushResponseBody;
    expect(body.results[0].success).toBe(false);
    expect(body.results[0].status).toBe('validation_error');
    expect(body.results[1].success).toBe(true);
    const planted = await env.DB.prepare(
      'SELECT local_uuid FROM app_users WHERE local_uuid = ?'
    )
      .bind(plantedUuid)
      .first();
    expect(planted).toBeNull();

    const manager = await roleAuthHeader('manager');
    const mgrBody = (await (
      await pushOperations(manager, [
        pushOp('app_users', 'create', {
          local_uuid: uniqueUuid('mgr-user'),
          username: 'manager-created',
          password: 'pbkdf2$hash',
          user_type: 'staff',
          created_at: 1700000000,
          updated_at: 1700000000,
        }),
      ])
    ).json()) as PushResponseBody;
    expect(mgrBody.results[0].success).toBe(true);
    // حمولة التدقيق لا تخزن الاعتماد أبداً.
    const log = await env.DB.prepare(
      "SELECT payload FROM sync_log WHERE entity = 'app_users' ORDER BY id DESC LIMIT 1"
    ).first<{ payload: string }>();
    expect(log?.payload).not.toContain('pbkdf2$hash');
  });

  it('migrate and device tokens are manager/admin only', async () => {
    const auth = await adminAuthHeader();
    const staff = await roleAuthHeader('staff');
    const manager = await roleAuthHeader('manager');
    const migUuid = uniqueUuid('mig');
    const sql =
      `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at, last_modified) ` +
      `VALUES ('${migUuid}', 'MIG-1', 'double', 80, 'available', 1700000000, 1700000000, 1700000000);`;

    const staffMig = await SELF.fetch('https://example.com/api/sync/migrate', {
      method: 'POST',
      headers: { Authorization: staff, 'Content-Type': 'application/sql' },
      body: sql,
    });
    expect(staffMig.status).toBe(403);
    expect(
      await env.DB.prepare('SELECT local_uuid FROM rooms WHERE local_uuid = ?')
        .bind(migUuid)
        .first()
    ).toBeNull();

    const mgrMig = await SELF.fetch('https://example.com/api/sync/migrate', {
      method: 'POST',
      headers: { Authorization: manager, 'Content-Type': 'application/sql' },
      body: sql,
    });
    expect(mgrMig.status).toBe(200);

    // ✅ (2026-12-19) staff لا يسجّل جهازاً عشوائياً؛ المدير يسجّل.
    const staffReg = await SELF.fetch('https://example.com/api/devices/register', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: staff },
      body: JSON.stringify({ deviceId: 'device-staff', fcmToken: 'tok-1' }),
    });
    expect(staffReg.status).toBe(403);
    const mgrReg = await SELF.fetch('https://example.com/api/devices/register', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: manager },
      body: JSON.stringify({ deviceId: 'device-staff', fcmToken: 'tok-1' }),
    });
    expect(mgrReg.status).toBe(200);
    const staffTokens = await SELF.fetch(
      'https://example.com/api/devices/tokens',
      { headers: { Authorization: staff } }
    );
    expect(staffTokens.status).toBe(403);
    const mgrTokens = await SELF.fetch(
      'https://example.com/api/devices/tokens',
      { headers: { Authorization: manager } }
    );
    expect(mgrTokens.status).toBe(200);
    expect(
      ((await mgrTokens.json()) as { tokens: string[] }).tokens
    ).toContain('tok-1');
    void auth;
  });

  it('record endpoint returns one row by UUID with role isolation', async () => {
    const auth = await adminAuthHeader();
    const room = await seedSensitiveRows(auth);
    const staff = await roleAuthHeader('staff');
    const get = (qs: string, header: string) =>
      SELF.fetch(`https://example.com/api/sync/record?${qs}`, {
        headers: { Authorization: header },
      });

    const okRes = await get(
      `entity=rooms&local_uuid=${room.local_uuid}`,
      staff
    );
    expect(okRes.status).toBe(200);
    const okBody = (await okRes.json()) as {
      record: Record<string, unknown>;
    };
    expect(okBody.record.price).toBe(321);
    expect(okBody.record._entity).toBe('rooms');

    expect(
      (await get(`entity=app_users&local_uuid=${appUserUuid}`, staff)).status
    ).toBe(403);
    const adminUser = await get(
      `entity=app_users&local_uuid=${appUserUuid}`,
      auth
    );
    expect(adminUser.status).toBe(200);
    const adminBody = (await adminUser.json()) as {
      record: Record<string, unknown>;
    };
    expect(adminBody.record.password).toBe('pbkdf2$stored-hash');
    expect('password_hash' in adminBody.record).toBe(false);

    expect(
      (await get(`entity=rooms&local_uuid=${uniqueUuid('ghost')}`, auth))
        .status
    ).toBe(404);
    expect((await get('entity=nope&local_uuid=x', auth)).status).toBe(400);
    expect((await get('entity=rooms', auth)).status).toBe(400);
    expect(
      (await get(`entity=devices&local_uuid=${room.local_uuid}`, auth)).status
    ).toBe(403);
  });

  it('unknown entity push is a permanent validation_error, not retryable', async () => {
    const auth = await adminAuthHeader();
    const body = (await (
      await pushOperations(auth, [
        pushOp('no_such_entity', 'create', { local_uuid: uniqueUuid('x') }),
      ])
    ).json()) as PushResponseBody;
    expect(body.results[0].success).toBe(false);
    expect(body.results[0].status).toBe('validation_error');
  });
});
