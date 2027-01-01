// ═══════════════════════════════════════════════════════════════════
//  انحدارات أمنية (تدقيق 2027-01-02) — see SECURITY.md
//  1) الحذف الناعم عبر عملية create مع deleted_at كان يتجاوز كل بوابات
//     الحذف (isDeleteOperation كان يتجاهل create).
//  2) تعديل سعر غرفة قائمة من staff بلا بوابة (مسار المزامنة قبل ما يرفضه
//     مسار AI). إنشاء غرفة جديدة بسعر يبقى متاحاً (تعريف لا تعديل).
//  3) سقف الصلاحية: حساب خدمة staff لا يتصرّف باسم حساب app_user إداري
//     حتى لو ادّعى UUID ونسخة اعتمادات صحيحة.
// ═══════════════════════════════════════════════════════════════════
import { env, SELF } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import {
  adminAuthHeader,
  paymentPayload,
  pushOp,
  pushOperations,
  resetDb,
  roomPayload,
  uniqueUuid,
} from './helpers';
import type { PushResponseBody } from './helpers';

async function roleAuthHeader(role: 'manager' | 'staff'): Promise<string> {
  const auth = await adminAuthHeader();
  const res = await SELF.fetch('https://example.com/api/auth/register', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Authorization: auth },
    body: JSON.stringify({ username: `${role}-${uniqueUuid('u')}`, password: 'role-pw-123', role }),
  });
  expect(res.status).toBe(201);
  return `Bearer ${((await res.json()) as { token: string }).token}`;
}

async function row(table: string, uuid: string): Promise<Record<string, unknown> | null> {
  return env.DB.prepare(`SELECT * FROM ${table} WHERE local_uuid = ?`).bind(uuid)
    .first<Record<string, unknown>>();
}

beforeEach(async () => {
  await resetDb();
});

describe('security regressions 2027-01-02', () => {
  it('create + deleted_at cannot bypass payments.delete (soft-delete via create)', async () => {
    const admin = await adminAuthHeader();
    const uuid = uniqueUuid('pay');
    const created = await pushOperations(admin, [pushOp('payments', 'create', { ...paymentPayload(), local_uuid: uuid })]);
    expect(((await created.json()) as PushResponseBody).summary.success).toBe(1);

    const staff = await roleAuthHeader('staff');
    const now = Math.floor(Date.now() / 1000);
    const res = await pushOperations(staff, [
      pushOp('payments', 'create', { ...paymentPayload(), local_uuid: uuid, deleted_at: 1 }, { updatedAt: now }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.results[0]?.status).toBe('permission_revoked');
    expect((await row('payments', uuid))?.deleted_at).toBeNull();
  });

  it('staff cannot change the price of an existing room; creating a room with a price stays allowed', async () => {
    const admin = await adminAuthHeader();
    const uuid = uniqueUuid('room');
    const created = await pushOperations(admin, [pushOp('rooms', 'create', { ...roomPayload(), local_uuid: uuid })]);
    expect(((await created.json()) as PushResponseBody).summary.success).toBe(1);

    const staff = await roleAuthHeader('staff');
    const now = Math.floor(Date.now() / 1000);
    const update = await pushOperations(staff, [pushOp('rooms', 'update', { local_uuid: uuid, price: 9_000_000 }, { updatedAt: now })]);
    expect(((await update.json()) as PushResponseBody).results[0]?.status).toBe('permission_revoked');
    expect(Number((await row('rooms', uuid))?.price)).toBe(Number(roomPayload().price));

    const fresh = await pushOperations(staff, [pushOp('rooms', 'create', { ...roomPayload(), local_uuid: uniqueUuid('room') }, { updatedAt: now })]);
    expect(((await fresh.json()) as PushResponseBody).summary.success).toBe(1);
  });

  it('a staff service token cannot act as an administrative app_user (actor ceiling)', async () => {
    const admin = await adminAuthHeader();
    const adminAppUser = uniqueUuid('appu');
    const made = await pushOperations(admin, [
      pushOp('app_users', 'create', {
        local_uuid: adminAppUser,
        username: `adm-${uniqueUuid('u')}`,
        full_name: 'Admin Human',
        user_type: 'admin',
        permissions: '[]',
        active: 1,
        credentials_version: 0,
      }),
    ]);
    expect(((await made.json()) as PushResponseBody).summary.success).toBe(1);

    const staff = await roleAuthHeader('staff');
    const now = Math.floor(Date.now() / 1000);
    const res = await pushOperations(staff, [
      pushOp('payments', 'delete', { local_uuid: uniqueUuid('x') }, {
        updatedAt: now,
        actor: { appUserUuid: adminAppUser, credentialsVersion: 0 },
      }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.results[0]?.status).toBe('permission_revoked');
    expect(body.results[0]?.error).toContain('أعلى صلاحية');
  });
});
