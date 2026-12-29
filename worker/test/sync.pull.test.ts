// ═══════════════════════════════════════════════════════════════
//  sync.pull.test.ts — plan task 1.4 (+ 2.5 echo filter)
//  Cursor semantics, pagination, limit clamping, unknown entity,
//  echo filter (exclude_device), monotonic cursor guarantee.
// ═══════════════════════════════════════════════════════════════

import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import {
  resetDb,
  adminAuthHeader,
  pull,
  pushOp,
  pushOperations,
  roomPayload,
  type PullResponseBody,
  type PushResponseBody,
} from './helpers';

beforeEach(async () => {
  await resetDb();
});


async function seedRooms(count: number, device = 'device-A'): Promise<string[]> {
  const auth = await adminAuthHeader();
  const uuids: string[] = [];
  const ops = Array.from({ length: count }, () => {
    const p = roomPayload({ device_id: device });
    uuids.push(p.local_uuid as string);
    return pushOp('rooms', 'create', p);
  });
  // batches of 100
  for (let i = 0; i < ops.length; i += 100) {
    const res = await pushOperations(auth, ops.slice(i, i + 100));
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.failed).toBe(0);
  }
  return uuids;
}

describe('pull: pagination + cursor', () => {
  it('drains to exhaustion: pages until has_more=false, no dupes, monotonic cursor', async () => {
    const auth = await adminAuthHeader();
    await seedRooms(30);

    let cursor = '0';
    let total = 0;
    const seen = new Set<string>();
    let lastCursor = -1;
    for (let page = 0; page < 10; page++) {
      const data = await pull(auth, { cursor, limit: '7' });
      expect(data.changes.length).toBeLessThanOrEqual(7);
      for (const c of data.changes) {
        const uuid = c.local_uuid as string;
        expect(seen.has(uuid)).toBe(false); // no duplicates across pages
        seen.add(uuid);
      }
      total += data.changes.length;
      const numeric = parseInt(data.cursor, 10);
      expect(numeric).toBeGreaterThanOrEqual(lastCursor); // monotonic
      lastCursor = numeric;
      cursor = data.cursor;
      if (!data.has_more) break;
    }
    expect(total).toBe(30);
    expect(seen.size).toBe(30);
  });

  it('cursor never skips records: every record between pages is returned', async () => {
    const auth = await adminAuthHeader();
    await seedRooms(25);
    const first = await pull(auth, { limit: '10' });
    expect(first.changes).toHaveLength(10);
    // resume from the returned cursor
    const second = await pull(auth, { cursor: first.cursor, limit: '10' });
    expect(second.changes).toHaveLength(10);
    const uuids1 = new Set(first.changes.map((c) => c.local_uuid));
    const uuids2 = new Set(second.changes.map((c) => c.local_uuid));
    for (const u of uuids2) expect(uuids1.has(u)).toBe(false);
    const third = await pull(auth, { cursor: second.cursor, limit: '10' });
    expect(third.changes).toHaveLength(5);
  });

  it('clamps limit to [1, 200] and defaults to 200', async () => {
    const auth = await adminAuthHeader();
    await seedRooms(5);
    const zero = await pull(auth, { limit: '0' }); // → clamped to 1
    expect(zero.changes).toHaveLength(1);
    const negative = await pull(auth, { limit: '-50' }); // → clamped to 1
    expect(negative.changes).toHaveLength(1);
    const huge = await pull(auth, { limit: '9999' }); // → clamped to 200
    expect(huge.changes).toHaveLength(5);
    const def = await pull(auth);
    expect(def.changes).toHaveLength(5);
  });

  it('rejects unknown entity before touching SQL (400)', async () => {
    const auth = await adminAuthHeader();
    const res = await fetchWithAuth('/api/sync/pull?entity=not_an_entity', auth);
    expect(res.status).toBe(400);
    const body = (await res.json()) as { error: string };
    expect(body.error).toContain('Unknown entity');
    // …and must NOT leak SQL details
    expect(JSON.stringify(body)).not.toContain('SELECT');
  });

  it('returns an empty page (not an error) when caught up', async () => {
    const auth = await adminAuthHeader();
    const data = await pull(auth, { cursor: '99999999999' });
    expect(data.changes).toEqual([]);
    expect(data.has_more).toBe(false);
    expect(data.cursor).toBe('99999999999'); // cursor preserved, not rewound
  });

  it('does not advance cursor when one entity table fails', async () => {
    const auth = await adminAuthHeader();
    await seedRooms(1);

    // Simulate a transient D1 schema/table failure after data already exists.
    // A client must be able to retry from the same checkpoint; advancing past
    // this table would make its rows permanently invisible to that client.
    await env.DB.prepare('DROP TABLE rooms').run();

    const res = await fetchWithAuth('/api/sync/pull?cursor=0&limit=200', auth);
    expect(res.status).toBe(200);
    const data = (await res.json()) as PullResponseBody;
    expect(data.errors.some((error) => error.entity === 'rooms')).toBe(true);
    // ✅ (2026-12-23) اسم الكيان يصل العميل، نص SQL الخام لا يصل.
    expect(JSON.stringify(data.errors)).not.toContain('no such table');
    expect(JSON.stringify(data.errors)).not.toContain('SELECT');
    expect(data.cursor).toBe('0');
    expect(data.has_more).toBe(false);
  });

  // ✅ (2026-09-10) مؤشر تقدم السحب الكامل — «حجم السحب والمتبقي»
  describe('remaining (include_remaining=1 — full-pull progress)', () => {
    it('is null by default (delta pulls stay cheap)', async () => {
      const auth = await adminAuthHeader();
      await seedRooms(5);
      const data = await pull(auth, { limit: '3' });
      expect(data.remaining).toBeNull();
    });

    it('counts rows left after the page across all tables', async () => {
      const auth = await adminAuthHeader();
      await seedRooms(10);
      const first = await pull(auth, { limit: '4', include_remaining: '1' });
      expect(first.changes).toHaveLength(4);
      expect(first.remaining).toBe(6);

      const second = await pull(auth, {
        cursor: first.cursor,
        limit: '4',
        include_remaining: '1',
      });
      expect(second.remaining).toBe(2);

      const last = await pull(auth, {
        cursor: second.cursor,
        limit: '4',
        include_remaining: '1',
      });
      expect(last.remaining).toBe(0);
      expect(last.has_more).toBe(false);
    });

    it('is 0 on an empty page at tail cursor', async () => {
      const auth = await adminAuthHeader();
      await seedRooms(3);
      const drained = await pull(auth, { include_remaining: '1' });
      expect(drained.remaining).toBe(0);
      const tail = await pull(auth, {
        cursor: drained.cursor,
        include_remaining: '1',
      });
      expect(tail.changes).toEqual([]);
      expect(tail.remaining).toBe(0);
    });
  });

  it('every pulled record carries _entity and server-sync fields', async () => {
    const auth = await adminAuthHeader();
    await seedRooms(2);
    const data = await pull(auth);
    for (const c of data.changes) {
      expect(c._entity).toBe('rooms');
      expect(typeof c.updated_at).toBe('number');
      expect(c.version).toBe(1);
      expect(c.local_uuid).toBeTruthy();
    }
  });
});

describe('pull: echo filter (plan 2.5 — exclude_device)', () => {
  it('excludes rows written by the requesting device, keeps everything else', async () => {
    const auth = await adminAuthHeader();
    await seedRooms(3, 'device-A');
    await seedRooms(2, 'device-B');

    const all = await pull(auth);
    expect(all.changes).toHaveLength(5);

    const withoutA = await pull(auth, { exclude_device: 'device-A' });
    expect(withoutA.changes).toHaveLength(2);
    for (const c of withoutA.changes) {
      expect(c.device_id).toBe('device-B');
    }
  });

  it('empty or missing exclude_device behaves like no filter', async () => {
    const auth = await adminAuthHeader();
    await seedRooms(3, 'device-A');
    const plain = await pull(auth);
    const empty = await pull(auth, { exclude_device: '' });
    expect(plain.changes).toHaveLength(empty.changes.length);
  });

  it('server-stamped rows (device_id "") are never excluded', async () => {
    const auth = await adminAuthHeader();
    await seedRooms(1, 'device-A');
    // Row created via API createRecord has device_id='device-A'; simulate a
    // server-originated row (device_id='') directly in D1:
    await env.DB.prepare(
      "UPDATE rooms SET device_id = '' WHERE local_uuid = (SELECT local_uuid FROM rooms LIMIT 1)"
    ).run();
    const filtered = await pull(auth, { exclude_device: 'device-A' });
    expect(filtered.changes).toHaveLength(1);
  });
});

describe('pull: tombstones ride the delta stream', () => {
  it('returns soft-deleted rows (tombstones) so other devices learn the deletion', async () => {
    const auth = await adminAuthHeader();
    const payload = roomPayload({ device_id: 'device-A' });
    const pushed = await pushOperations(auth, [pushOp('rooms', 'create', payload)]);
    const pushedBody = (await pushed.json()) as PushResponseBody;
    expect(pushedBody.summary.failed).toBe(0);

    await env.DB.prepare(
      'UPDATE rooms SET deleted_at = ?, updated_at = ? WHERE local_uuid = ?',
    )
      .bind(1700000100, 1700000100, payload.local_uuid)
      .run();

    const data = await pull(auth, { cursor: '0' });
    const tombstone = data.changes.find(
      (row) => row.local_uuid === payload.local_uuid,
    );
    // ✅ إصلاح «الحذف لا يصل إلى الأجهزة الأخرى»: الـ tombstone يُبَث في
    //    الدلتا ويحمل deleted_at غير فارغ ليطبّقه العميل كحذف محلي.
    expect(tombstone).toBeDefined();
    expect(tombstone?.deleted_at).toBe(1700000100);
  });

  it('excludes the deleting device own tombstone via exclude_device (echo filter)', async () => {
    const auth = await adminAuthHeader();
    const payload = roomPayload({ device_id: 'device-A' });
    await pushOperations(auth, [pushOp('rooms', 'create', payload)]);
    await env.DB.prepare(
      'UPDATE rooms SET deleted_at = ?, updated_at = ? WHERE local_uuid = ?',
    )
      .bind(1700000100, 1700000100, payload.local_uuid)
      .run();

    const data = await pull(auth, { cursor: '0', exclude_device: 'device-A' });
    expect(data.changes.some((row) => row.local_uuid === payload.local_uuid)).toBe(false);
  });

  it('tombstones_only=1 returns deleted rows exclusively (convergence sweep)', async () => {
    const auth = await adminAuthHeader();
    // صف حي + صف محذوف
    const live = roomPayload({ device_id: 'device-A' });
    const dead = roomPayload({ device_id: 'device-B' });
    await pushOperations(auth, [
      pushOp('rooms', 'create', live),
      pushOp('rooms', 'create', dead),
    ]);
    await env.DB.prepare(
      'UPDATE rooms SET deleted_at = ?, updated_at = ? WHERE local_uuid = ?',
    )
      .bind(1700000100, 1700000100, dead.local_uuid)
      .run();

    const res = await fetchWithAuth(
      '/api/sync/pull?cursor=0&limit=200&tombstones_only=1',
      auth,
    );
    expect(res.status).toBe(200);
    const data = (await res.json()) as { changes: Array<Record<string, unknown>> };
    expect(data.changes.length).toBeGreaterThanOrEqual(1);
    // كل ما عاد محذوف — والصف الحي غير موجود في النتيجة
    for (const row of data.changes) {
      expect(row['deleted_at']).not.toBeNull();
    }
    expect(
      data.changes.some((row) => row.local_uuid === live.local_uuid),
    ).toBe(false);
    expect(
      data.changes.some((row) => row.local_uuid === dead.local_uuid),
    ).toBe(true);
  });
});

describe('pull: sync_log + stats + conflicts endpoints', () => {
  it('/api/sync/log sanitises a negative or non-numeric offset to 0', async () => {
    // مراجعة 2026-12-30: offset كان يُمرَّر إلى D1 كما هو (سالب/NaN).
    const auth = await adminAuthHeader();
    await seedRooms(2);
    for (const offset of ['-5', 'abc']) {
      const res = await fetchWithAuth(`/api/sync/log?limit=2&offset=${offset}`, auth);
      expect(res.status).toBe(200);
      const body = (await res.json()) as { logs: unknown[]; offset: number };
      expect(body.offset).toBe(0);
      expect(body.logs).toHaveLength(2);
    }
  });

  it('/api/sync/log returns recorded operations with pagination', async () => {
    const auth = await adminAuthHeader();
    await seedRooms(3);
    const res = await fetchWithAuth('/api/sync/log?limit=2&offset=0', auth);
    expect(res.status).toBe(200);
    const body = (await res.json()) as { logs: unknown[]; limit: number; offset: number };
    expect(body.logs).toHaveLength(2);
    expect(body.limit).toBe(2);
  });

  it('/api/stats returns a count for every entity table incl. the 3 new ones', async () => {
    const auth = await adminAuthHeader();
    await seedRooms(2);
    const res = await fetchWithAuth('/api/stats', auth);
    expect(res.status).toBe(200);
    const body = (await res.json()) as { tables: Record<string, number> };
    expect(body.tables.rooms).toBe(2);
    // D7 gap closure: new tables are exposed
    expect(body.tables.inventory_items).toBe(0);
    expect(body.tables.inventory_transactions).toBe(0);
    expect(body.tables.blacklist).toBe(0);
    // Owner directive 2026-12-13: hotel_day_ledger rejoined the entity
    // mapping (reversal of plan D8) so /api/stats counts its table again.
    expect(body.tables.hotel_day_ledger).toBe(0);
  });

  it('/api/sync/conflicts starts empty and stays queryable', async () => {
    const auth = await adminAuthHeader();
    const res = await fetchWithAuth('/api/sync/conflicts', auth);
    expect(res.status).toBe(200);
    const body = (await res.json()) as { conflicts: unknown[] };
    expect(body.conflicts).toEqual([]);
  });
});

describe('pull: per-table isolation (missed D1 migration)', () => {
  it('one broken table degrades to partial 200 with errors, healthy tables still sync', async () => {
    const auth = await adminAuthHeader();
    await seedRooms(3);
    // Simulate a migration applied to code but not to live D1.
    // devices is pull-excluded (2026-12-18) — break a pulled table instead.
    await env.DB.prepare('DROP TABLE blacklist').run();
    const res = await fetchWithAuth('/api/sync/pull?cursor=0&limit=25', auth);
    expect(res.status).toBe(200);
    const body = (await res.json()) as {
      changes: Array<Record<string, unknown>>;
      cursor: string;
      has_more: boolean;
      errors: Array<{ entity: string; error: string }>;
    };
    expect(body.errors.some((e) => e.entity === 'blacklist')).toBe(true);
    // Healthy tables still flow through the same response.
    const roomRows = body.changes.filter((c) => c._entity === 'rooms');
    expect(roomRows).toHaveLength(3);
  });
});

describe('pull: devices excluded (owner directive 2026-12-18)', () => {
  it('never returns devices rows in full/delta/explicit pull, push still works', async () => {
    const auth = await adminAuthHeader();
    // Push to devices stays accepted (registry/FCM path unchanged).
    const devRes = await pushOperations(auth, [
      pushOp('devices', 'create', {
        local_uuid: 'device-row-uuid-1',
        device_id: 'device-B',
        device_name: 'هاتف الاستقبال',
        status: 'active',
      }),
    ]);
    const devBody = (await devRes.json()) as PushResponseBody;
    expect(devBody.summary.failed).toBe(0);
    await seedRooms(2);

    // Full pull (cursor=0) + remaining counter: rooms only, no devices,
    // and remaining must not count the devices row either.
    const full = await pull(auth, {
      cursor: '0',
      limit: '25',
      include_remaining: '1',
    });
    expect(full.changes.filter((c) => c._entity === 'devices')).toHaveLength(0);
    expect(full.changes.filter((c) => c._entity === 'rooms')).toHaveLength(2);
    expect(full.remaining).toBe(0);
    expect(full.errors).toEqual([]);

    // Explicit entity pull for devices is an empty page, not an error.
    const explicit = await pull(auth, {
      cursor: '0',
      limit: '25',
      entity: 'devices',
    });
    expect(explicit.changes).toHaveLength(0);
    expect(explicit.errors).toEqual([]);
    expect(explicit.has_more).toBe(false);
  });
});

async function fetchWithAuth(path: string, auth: string): Promise<Response> {
  const { SELF } = await import('cloudflare:test');
  return SELF.fetch(`https://example.com${path}`, { headers: { Authorization: auth } });
}
