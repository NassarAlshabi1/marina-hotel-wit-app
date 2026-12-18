// ═══════════════════════════════════════════════════════════════
//  sync.push.three-way-merge.test.ts — الدمج الثلاثي لكل حقل جوهري
//  (2026-12-16، أمر المالك «نفّذ الدمج الثلاثي للحقول الجوهرية»)
//
//  العميل يرسل base (القيم قبل تعديله) مع data (بعده):
//   • غيّره الجهاز فقط → يُطبَّق ولو خسر طابعه LWW.
//   • غيّره الخادم فقط → يبقى الخادمي (لا طمس بلقطة قديمة).
//   • غيّره الطرفان مختلفاً → تعارض حقيقي: يبقى الخادمي، يُسجَّل
//     three_way_merge، ويُرجَع في merge_conflicts.
//   • بلا base (Dart/قدامى) → LWW الحالي كما هو.
// ═══════════════════════════════════════════════════════════════

import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import {
  adminAuthHeader,
  pushOp,
  pushOperations,
  roomPayload,
  resetDb,
  type PushResponseBody,
} from './helpers';

beforeEach(async () => {
  await resetDb();
});

async function serverRow(localUuid: string): Promise<Record<string, unknown>> {
  const row = await env.DB.prepare('SELECT * FROM rooms WHERE local_uuid = ?')
    .bind(localUuid)
    .first<Record<string, unknown>>();
  expect(row).not.toBeNull();
  return row!;
}

async function conflictRows(localUuid: string) {
  const rows = await env.DB.prepare(
    'SELECT resolution FROM sync_conflicts WHERE entity_id = ?'
  )
    .bind(localUuid)
    .all<{ resolution: string }>();
  return rows.results;
}

async function createRoom(auth: string, overrides: Record<string, unknown> = {}) {
  const payload = roomPayload(overrides);
  const res = await pushOperations(auth, [pushOp('rooms', 'create', payload)]);
  const body = (await res.json()) as PushResponseBody;
  expect(body.summary.success).toBe(1);
  return payload;
}

/** تعديل خادمي من جهاز آخر (بلا base — مسار LWW) بطابع لاحق. */
async function serverEdit(
  auth: string,
  payload: Record<string, unknown>,
  changes: Record<string, unknown>
) {
  const server = await serverRow(payload.local_uuid as string);
  const res = await pushOperations(auth, [
    pushOp('rooms', 'update', { ...payload, ...changes }, {
      // ساعة مهيمنة على ساعة الإنشاء {device-A:1} — تعديل متسلسل نظيف
      // بلا تعارض LWW مسجل يلوّث تأكيدات الدمج.
      vectorClock: '{"device-A":1,"device-B":1}',
      updatedAt: (server.updated_at as number) + 100,
      deviceId: 'device-B',
    }),
  ]);
  const body = (await res.json()) as PushResponseBody;
  expect(body.summary.success).toBe(1);
  return serverRow(payload.local_uuid as string);
}

describe('three-way merge: disjoint field edits', () => {
  it('device-only field applies even when its timestamp would lose LWW; server-only field is not trampled by the stale snapshot', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100, status: 'available' });
    // جهاز آخر غيّر الحالة خادمياً بعد أن أخذ جهازنا لقطته.
    await serverEdit(auth, p, { status: 'occupied' });
    const before = await serverRow(p.local_uuid as string);

    // جهازنا غيّر السعر فقط، لكن لقطته تحمل الحالة القديمة وطابعه
    // أقدم من الخادم — بـLWW كان سيُرفض جملةً أو يطمس الحالة.
    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p, price: 250 }, {
        vectorClock: '{"device-A":1}',
        updatedAt: (before.updated_at as number) - 1000,
        base: { ...p },
      }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].merge_conflicts).toBeUndefined();

    const row = await serverRow(p.local_uuid as string);
    expect(row.price).toBe(250); // تعديل الجهاز طُبّق
    expect(row.status).toBe('occupied'); // تعديل الخادم لم يُطمس
    expect(await conflictRows(p.local_uuid as string)).toHaveLength(0);
  });

  it('both sides changed a field to the same value → no conflict', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100 });
    await serverEdit(auth, p, { price: 300 });

    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p, price: 300, type: 'suite' }, {
        base: { ...p },
      }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].merge_conflicts).toBeUndefined();
    const row = await serverRow(p.local_uuid as string);
    expect(row.price).toBe(300);
    expect(row.type).toBe('suite');
    expect(await conflictRows(p.local_uuid as string)).toHaveLength(0);
  });
});

describe('three-way merge: real same-field conflict', () => {
  it('keeps the server value, applies disjoint fields, records and returns the conflict', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100, type: 'double' });
    await serverEdit(auth, p, { price: 200 });

    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p, price: 300, type: 'suite' }, {
        base: { ...p },
      }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].merge_conflicts).toEqual(['price']);

    const row = await serverRow(p.local_uuid as string);
    expect(row.price).toBe(200); // الخادمي بقي — لا طمس صامت
    expect(row.type).toBe('suite'); // المنفصل طُبّق

    const conflicts = await conflictRows(p.local_uuid as string);
    expect(conflicts).toHaveLength(1);
    expect(conflicts[0].resolution).toBe('three_way_merge');
  });

  it('explicit null clear colliding with a server change conflicts instead of clearing', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { image_url: 'old.png' });
    await serverEdit(auth, p, { image_url: 'new.png' });

    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p, image_url: null }, { base: { ...p } }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.results[0].merge_conflicts).toEqual(['image_url']);
    const row = await serverRow(p.local_uuid as string);
    expect(row.image_url).toBe('new.png');
  });

  it('explicit null clear applies when the server did not touch the field', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { image_url: 'old.png' });
    await serverEdit(auth, p, { status: 'occupied' });

    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p, image_url: null }, { base: { ...p } }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.results[0].merge_conflicts).toBeUndefined();
    const row = await serverRow(p.local_uuid as string);
    expect(row.image_url).toBeNull();
    expect(row.status).toBe('occupied');
  });
});

describe('three-way merge: no device change / backward compatibility', () => {
  it('device changed nothing substantive → merged noop, version untouched', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100, status: 'available' });
    const afterServer = await serverEdit(auth, p, { status: 'occupied' });

    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p }, { base: { ...p } }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].status).toBe('merged');

    const row = await serverRow(p.local_uuid as string);
    expect(row.status).toBe('occupied');
    expect(row.version).toBe(afterServer.version);
    expect(row.updated_at).toBe(afterServer.updated_at);
    expect(await conflictRows(p.local_uuid as string)).toHaveLength(0);
  });

  it('without base the LWW contract is unchanged (older concurrent edit rejected)', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100, vector_clock: '{"device-A":3}' });
    const server = await serverRow(p.local_uuid as string);

    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p, price: 999 }, {
        vectorClock: '{"device-B":2}',
        updatedAt: (server.updated_at as number) - 1000,
        deviceId: 'device-B',
      }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1); // نجاح شكلي — الخادم فاز
    const row = await serverRow(p.local_uuid as string);
    expect(row.price).toBe(100);
  });

  it('explicit base:null and deviceId:null mean absent (Kotlin serializeNulls), create applies', async () => {
    const auth = await adminAuthHeader();
    const p = roomPayload({ price: 12250 });
    const res = await pushOperations(auth, [
      pushOp('rooms', 'create', p, { base: null, deviceId: null }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    const row = await serverRow(p.local_uuid as string);
    expect(row.price).toBe(12250);
  });

  it('array base is a validation_error, never silently merged', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100 });
    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p, price: 250 }, { base: [1, 2] }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.results[0].success).toBe(false);
    expect(body.results[0].status).toBe('validation_error');
    expect(body.results[0].error).toContain('base must be an object');
  });

  it('malformed base is a validation_error, never silently merged', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100 });
    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p, price: 250 }, { base: 'not-an-object' }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.results[0].success).toBe(false);
    expect(body.results[0].status).toBe('validation_error');
    const row = await serverRow(p.local_uuid as string);
    expect(row.price).toBe(100);
  });
});
