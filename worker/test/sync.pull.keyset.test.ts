// ═══════════════════════════════════════════════════════════════
//  sync.pull.keyset.test.ts — مراجعة UUID والمزامنة 2026-12-30 (W7)
//
//  المؤشر المركّب (updated_at, local_uuid): رفع سقف MAX_PULL_WINDOW
//  لمجموعة الصفوف المتشاركة في الطابع، بقراءة فقط — لا يُعدَّل صف
//  ولا طابع ولا رابط على D1.
//
//  • العقد القديم (بلا cursor_uuid) كما هو: صفحات كاملة المجموعات.
//  • الوضع المركّب: قطع داخل المجموعة مشروع لأن الاستئناف دقيق.
//  • ترتيب الاستئناف = ترتيب SQL (BINARY) لا localeCompare.
//  • الانتقال من العقد القديم إلى المركّب بلا تكرار ولا تخطٍّ.
//  • Work الأقدم/الأحدث: عميل حديث أمام Worker يتجاهل cursor_uuid
//    لا يعتمد عليه إلا بعد رؤية علم keyset_cursor.
// ═══════════════════════════════════════════════════════════════

import { env, SELF } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import {
  resetDb,
  adminAuthHeader,
  pull,
  uniqueUuid,
  type PullResponseBody,
} from './helpers';

beforeEach(async () => {
  await resetDb();
});

const T = 1_700_000_100;

/** إدراج مباشر لصف rooms بطابع محدد (يتجاوز مخصّص الطوابع الفريدة). */
async function seedRoomAt(
  updatedAt: number,
  overrides: { localUuid?: string; roomNumber?: string; deviceId?: string; deletedAt?: number | null } = {}
): Promise<string> {
  const uuid = overrides.localUuid ?? uniqueUuid('r');
  const roomNumber = overrides.roomNumber ?? uniqueUuid('n');
  await env.DB.prepare(
    `INSERT INTO rooms
       (room_number, type, price, status, cleaning_status, requires_maintenance,
        local_uuid, created_at, updated_at, deleted_at, last_modified, version, origin,
        vector_clock, device_id)
     VALUES (?, 'double', 100.0, 'available', 'clean', 0,
        ?, ?, ?, ?, ?, 1, 'local', '{}', ?)`
  )
    .bind(
      roomNumber,
      uuid,
      updatedAt,
      updatedAt,
      overrides.deletedAt ?? null,
      updatedAt,
      overrides.deviceId ?? 'legacy-device'
    )
    .run();
  return uuid;
}

async function seedBlacklistAt(updatedAt: number, localUuid: string): Promise<void> {
  await env.DB.prepare(
    `INSERT INTO blacklist (local_uuid, name, created_at, updated_at, device_id)
     VALUES (?, ' tied ', ?, ?, 'legacy-device')`
  )
    .bind(localUuid, updatedAt, updatedAt)
    .run();
}

/** ترتيب BINARY — مطابق لترتيب SQLite لنصوص UTF-8. */
function binaryCompare(a: string, b: string): number {
  return a < b ? -1 : a > b ? 1 : 0;
}

type Position = { ts: number; uuid: string | null };

function positionAfter(prev: Position, next: Position): boolean {
  if (next.ts !== prev.ts) return next.ts > prev.ts;
  if (next.uuid === null) return false;
  if (prev.uuid === null) return true;
  return binaryCompare(next.uuid, prev.uuid) > 0;
}

/**
 * تصفّح كامل بالمؤشر المركّب حتى has_more=false. يتحقق في كل صفحة من:
 * التقدّم الصارم للموضع، أن الصفوف المسلَّمة تقع كلها بعد موضع الطلب
 * وقبل موضع الرد، وأن لا صف يُسلَّم مرتين.
 */
async function drainKeyset(
  auth: string,
  params: Record<string, string | number>,
  maxPages = 400,
  start: Position = { ts: 0, uuid: null }
): Promise<{ served: string[]; pages: number }> {
  const served: string[] = [];
  const seen = new Set<string>();
  let pos: Position = start;
  // الصفحات المطلوبة بلا uuid تُبنى بالعقد القديم (مجموعات كاملة، ترتيب
  // داخلي لغوي) — يُتحقق فيها من التقدّم وعدم التكرار فقط.
  let sawLegacyPage = false;
  for (let page = 0; page < maxPages; page++) {
    const query: Record<string, string> = { cursor: String(pos.ts), limit: String(params.limit) };
    if (pos.uuid !== null) query.cursor_uuid = pos.uuid;
    for (const [k, v] of Object.entries(params)) {
      if (k !== 'limit') query[k] = String(v);
    }
    const data = await pull(auth, query);
    expect(data.keyset_cursor).toBe(true);
    const keys = data.changes.map((c) => `${String(c._entity)}:${String(c.local_uuid)}`);
    const legacyPage = pos.uuid === null;
    sawLegacyPage = sawLegacyPage || legacyPage;
    // مرتّبة بترتيب SQL ومتوافقة مع موضع الطلب (في الوضع المركّب)
    for (let i = 0; i < data.changes.length; i++) {
      const row: Position = { ts: Number(data.changes[i].updated_at), uuid: String(data.changes[i].local_uuid) };
      if (legacyPage) {
        expect(row.ts).toBeGreaterThanOrEqual(pos.ts);
      } else {
        expect(positionAfter(pos, row)).toBe(true);
      }
      if (i > 0 && !legacyPage) {
        expect(positionAfter(
          { ts: Number(data.changes[i - 1].updated_at), uuid: String(data.changes[i - 1].local_uuid) },
          row
        )).toBe(true);
      }
      expect(seen.has(keys[i])).toBe(false);
      seen.add(keys[i]);
    }
    served.push(...keys);
    const next: Position = { ts: parseInt(data.cursor, 10), uuid: data.cursor_uuid ?? null };
    if (!data.has_more) {
      expect(sawLegacyPage || next.uuid !== null).toBe(true);
      return { served, pages: page + 1 };
    }
    expect(positionAfter(pos, next)).toBe(true);
    // المؤشر المعاد لا يتجاوز آخر صف سُلِّم (وإلا تُخُطِّت صفوف)
    if (data.changes.length > 0) {
      const last: Position = {
        ts: Number(data.changes[data.changes.length - 1].updated_at),
        uuid: String(data.changes[data.changes.length - 1].local_uuid),
      };
      expect(positionAfter(next, last)).toBe(false);
    }
    pos = next;
  }
  throw new Error('keyset drain did not finish');
}

describe('pull: keyset cursor (W7) — legacy contract intact', () => {
  it('without cursor_uuid the page stays group-complete and reports the binary-max uuid of the boundary group', async () => {
    const auth = await adminAuthHeader();
    // مزيج أحرف كبيرة/صغيرة: الترتيب اللغوي يخالف البايتي
    const uuids = ['a-1', 'B-2', 'Z-3', 'b-4', 'A-5', 'z-6', 'c-7'];
    for (const [i, u] of uuids.entries()) {
      await seedRoomAt(T, { localUuid: u, roomNumber: `G${i}` });
    }
    const data = await pull(auth, { cursor: '0', limit: '2' });
    expect(data.keyset_cursor).toBe(true);
    expect(data.changes).toHaveLength(7); // المجموعة كاملة رغم limit=2
    expect(data.has_more).toBe(false);
    expect(data.cursor).toBe(String(T));
    expect(data.cursor_uuid).toBe('z-6'); // الأكبر بايتياً، لا لغوياً ('Z-3' لغوياً)
  });

  it('an explicit empty cursor_uuid means the timestamp-only position', async () => {
    const auth = await adminAuthHeader();
    await seedRoomAt(T, { localUuid: 'mid' });
    await seedRoomAt(T, { localUuid: 'zzz' });
    const data = await pull(auth, { cursor: String(T - 1), cursor_uuid: '', limit: '1' });
    expect(data.changes).toHaveLength(2);
    expect(data.has_more).toBe(false);
  });

  it('rejects a malformed cursor_uuid with 400 instead of silently dropping it', async () => {
    const auth = await adminAuthHeader();
    for (const bad of [' padded', 'x\u0001y', 'u'.repeat(257)]) {
      const res = await SELF.fetch(
        `https://example.com/api/sync/pull?cursor=0&limit=1&cursor_uuid=${encodeURIComponent(bad)}`,
        { headers: { Authorization: auth } }
      );
      expect(res.status).toBe(400);
    }
  });
});

describe('pull: keyset cursor (W7) — lossless mid-group paging', () => {
  it('cuts inside a same-timestamp group and resumes in SQL (binary) order with no loss and no duplicates', async () => {
    const auth = await adminAuthHeader();
    const group = ['a-1', 'B-2', 'Z-3', 'b-4', 'A-5', 'z-6', 'c-7'];
    for (const [i, u] of group.entries()) {
      await seedRoomAt(T, { localUuid: u, roomNumber: `G${i}` });
    }
    await seedRoomAt(T - 50, { localUuid: 'before' });
    await seedRoomAt(T + 50, { localUuid: 'after' });

    // بداية بالمفتاح المركّب (عميل انتقل إليه مسبقاً) — الصفحات تقطع داخل المجموعة
    const { served, pages } = await drainKeyset(
      auth,
      { limit: 2, entity: 'rooms' },
      400,
      { ts: T - 100, uuid: 'seed' }
    );
    expect(pages).toBe(5); // 9 صفوفاً: 2+2+2+2+1
    const groupServed = served.filter((k) => group.includes(k.split(':')[1]));
    const expected = [...group].sort(binaryCompare).map((u) => `rooms:${u}`);
    expect(groupServed).toEqual(expected);
    expect(served).toHaveLength(9);
  });

  it('moves from the legacy cursor to the keyset cursor without replaying or skipping the boundary group', async () => {
    const auth = await adminAuthHeader();
    const group = ['a-1', 'B-2', 'Z-3', 'b-4', 'A-5', 'z-6'];
    for (const [i, u] of group.entries()) {
      await seedRoomAt(T, { localUuid: u, roomNumber: `G${i}` });
    }
    for (const [i, u] of ['n1', 'n2', 'n3'].entries()) {
      await seedRoomAt(T + 10 + i, { localUuid: u, roomNumber: `N${i}` });
    }
    // صفحة أولى بالعقد القديم (لا cursor_uuid عند العميل بعد)
    const first = await pull(auth, { cursor: '0', limit: '3', entity: 'rooms' });
    expect(first.changes).toHaveLength(6);
    expect(first.has_more).toBe(true);
    expect(first.cursor).toBe(String(T));
    expect(first.cursor_uuid).toBe('z-6');
    // الاستئناف بالمفتاح المركّب من الموضع الذي أعاده الخادم
    const rest = await pull(auth, {
      cursor: first.cursor,
      cursor_uuid: first.cursor_uuid as string,
      limit: '3',
      entity: 'rooms',
    });
    expect(rest.changes.map((c) => c.local_uuid)).toEqual(['n1', 'n2', 'n3']);
    expect(rest.has_more).toBe(false);
  });

  it('a group larger than MAX_PULL_WINDOW drains in keyset mode while the legacy contract still reports the cap', async () => {
    const auth = await adminAuthHeader();
    const total = 20_050;
    // إدراج جماعي بلا متغيرات مربوطة (D1 يحدّ عددها بـ100 لكل عبارة)
    await env.DB.prepare(
      `INSERT INTO rooms
         (room_number, type, price, status, cleaning_status, requires_maintenance,
          local_uuid, created_at, updated_at, deleted_at, last_modified, version, origin,
          vector_clock, device_id)
       WITH RECURSIVE seq(i) AS (
         SELECT 0 UNION ALL SELECT i + 1 FROM seq WHERE i < ${total - 1}
       )
       SELECT 'BIG-' || printf('%06d', i), 'double', 100.0, 'available', 'clean', 0,
              'big-' || printf('%06d', i), ${T}, ${T}, NULL, ${T}, 1, 'local', '{}', 'legacy-device'
       FROM seq`
    ).run();
    const count = await env.DB.prepare('SELECT COUNT(*) AS c FROM rooms').first<{ c: number }>();
    expect(count?.c).toBe(total);

    // العقد القديم: المجموعة فوق السقف → خطأ مُسمّى ولا تقدّم
    const legacy = await pull(auth, { cursor: '0', limit: '500', entity: 'rooms' });
    expect(legacy.has_more).toBe(false);
    expect(legacy.changes).toHaveLength(0);
    expect(legacy.errors.some((e) => e.error.includes('duplicate updated_at group exceeds'))).toBe(true);

    // الوضع المركّب: تصفّح كامل بلا فقد ولا تكرار
    const { served, pages } = await drainKeyset(
      auth,
      { limit: 500, entity: 'rooms' },
      400,
      { ts: T - 1, uuid: 'seed' }
    );
    expect(served).toHaveLength(total);
    expect(pages).toBe(41);
  }, 120_000);

  it('never splits a cross-table tie on (updated_at, local_uuid)', async () => {
    const auth = await adminAuthHeader();
    await seedRoomAt(T, { localUuid: 'a', roomNumber: 'RA' });
    await seedRoomAt(T, { localUuid: 'tie', roomNumber: 'RT' });
    await seedBlacklistAt(T, 'tie');
    await seedRoomAt(T, { localUuid: 'z', roomNumber: 'RZ' });

    // limit=2 يقطع بين rooms:tie وblacklist:tie — الامتداد يحملهما معاً
    const page = await pull(auth, { cursor: String(T - 1), cursor_uuid: 'seed', limit: '2' });
    expect(page.changes.map((c) => `${c._entity}:${c.local_uuid}`)).toEqual([
      'rooms:a',
      'rooms:tie',
      'blacklist:tie',
    ]);
    expect(page.has_more).toBe(true);
    expect(page.cursor).toBe(String(T));
    expect(page.cursor_uuid).toBe('tie');
    const next = await pull(auth, { cursor: page.cursor, cursor_uuid: page.cursor_uuid as string, limit: '2' });
    expect(next.changes.map((c) => `${c._entity}:${c.local_uuid}`)).toEqual(['rooms:z']);
    expect(next.has_more).toBe(false);
  });

  it('echo filter applies on every keyset page', async () => {
    const auth = await adminAuthHeader();
    for (const [i, u] of ['d1', 'd2', 'd3', 'd4'].entries()) {
      await seedRoomAt(T, { localUuid: `own-${u}`, roomNumber: `O${i}`, deviceId: 'device-X' });
      await seedRoomAt(T, { localUuid: `oth-${u}`, roomNumber: `H${i}`, deviceId: 'device-Y' });
    }
    const { served } = await drainKeyset(auth, { limit: 2, entity: 'rooms', exclude_device: 'device-X' });
    expect(served).toHaveLength(4);
    expect(served.every((k) => k.includes('oth-'))).toBe(true);
  });

  it('remaining excludes rows at the cursor timestamp that precede cursor_uuid', async () => {
    const auth = await adminAuthHeader();
    for (const [i, u] of ['k1', 'k2', 'k3', 'k4', 'k5'].entries()) {
      await seedRoomAt(T, { localUuid: u, roomNumber: `K${i}` });
    }
    const page = await pull(auth, {
      cursor: String(T),
      cursor_uuid: 'k2',
      limit: '2',
      entity: 'rooms',
      include_remaining: '1',
    });
    expect(page.changes.map((c) => c.local_uuid)).toEqual(['k3', 'k4']);
    expect(page.remaining).toBe(1);
  });

  it('an exhausted keyset position holds its place and echoes the uuid', async () => {
    const auth = await adminAuthHeader();
    await seedRoomAt(T, { localUuid: 'last' });
    const data = await pull(auth, { cursor: String(T), cursor_uuid: 'last', limit: '5', entity: 'rooms' });
    expect(data.changes).toHaveLength(0);
    expect(data.has_more).toBe(false);
    expect(data.cursor).toBe(String(T));
    expect(data.cursor_uuid).toBe('last');
  });

  it('tombstones_only pages by the composite cursor too', async () => {
    const auth = await adminAuthHeader();
    for (const [i, u] of ['t1', 't2', 't3'].entries()) {
      await seedRoomAt(T, { localUuid: u, roomNumber: `T${i}`, deletedAt: T });
    }
    await seedRoomAt(T, { localUuid: 'alive', roomNumber: 'AL', deletedAt: null });
    const { served } = await drainKeyset(auth, { limit: 1, entity: 'rooms', tombstones_only: '1' });
    expect(served).toEqual(['rooms:t1', 'rooms:t2', 'rooms:t3']);
  });
});
