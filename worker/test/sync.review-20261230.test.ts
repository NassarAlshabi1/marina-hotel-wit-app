// ═══════════════════════════════════════════════════════════════
//  sync.review-20261230.test.ts — مراجعة UUID والمزامنة (2026-12-30)
//
//  يحرس إصلاحات طبقة Worker/D1 عن المراجعة الهندسية الشاملة:
//   1) إعادة محاولة update على local_uuid غائب (أُعيد توجيهه داخلياً
//      إلى create) تُعاد نتيجتها ولا تُرفض بخلل بصمة idempotency.
//   2) تحديث خسر سباقاً أمام حذف مُلتزم بنفس النسخة، مع فشل تثبيت
//      المطالبة، يُردّ له lost_race عند إعادة المحاولة — لا نجاحاً
//      كاذباً مستنداً إلى سجل حذفٍ ليس له.
//   3) الحذف الناعم عبر update (deleted_at في الحمولة): الطابع بثوانٍ
//      مطبَّع، وغير الصالح يُختم بوقت الخادم، وسجل المزامنة يقول
//      'delete' لا 'update'.
// ═══════════════════════════════════════════════════════════════

import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { Database } from '../src/database';
import migrationSql0021 from '../migrations/0021_sync_pull_indexes.sql?raw';
import {
  resetDb,
  adminAuthHeader,
  pushOp,
  pushOperations,
  roomPayload,
  uniqueUuid,
  type PushResponseBody,
} from './helpers';

beforeEach(async () => {
  await resetDb();
});

async function pushOnce(
  op: Record<string, unknown>
): Promise<PushResponseBody['results'][number]> {
  const auth = await adminAuthHeader();
  const res = await pushOperations(auth, [op]);
  expect(res.status).toBe(200);
  const body = (await res.json()) as PushResponseBody;
  expect(body.results).toHaveLength(1);
  return body.results[0];
}

async function roomRow(localUuid: string): Promise<Record<string, unknown> | null> {
  return env.DB.prepare('SELECT * FROM rooms WHERE local_uuid = ?')
    .bind(localUuid)
    .first<Record<string, unknown>>();
}

async function syncLogRows(localUuid: string): Promise<Array<Record<string, unknown>>> {
  const result = await env.DB.prepare(
    'SELECT operation, version, payload FROM sync_log WHERE entity = ? AND entity_id = ? ORDER BY version'
  )
    .bind('rooms', localUuid)
    .all<Record<string, unknown>>();
  return result.results ?? [];
}

// ─── 1) بصمة idempotency عبر إعادة التوجيه update → create ───────────────

describe('idempotency fingerprint across the update→create redirect', () => {
  it('retrying the same update for a still-unknown local_uuid replays instead of failing', async () => {
    const payload = roomPayload();
    const key = uniqueUuid('idem');
    const op = pushOp('rooms', 'update', payload, {
      idempotencyKey: key,
      updatedAt: 1700000100,
    });

    const first = await pushOnce(op);
    expect(first.success).toBe(true);
    expect(first.status).toBeUndefined();
    expect(await roomRow(String(payload.local_uuid))).not.toBeNull();

    // العميل يعيد الطلب نفسه حرفياً (نفس المفتاح، update لا create).
    const retry = await pushOnce(op);
    expect(retry.success).toBe(true);
    expect(retry.status).not.toBe('conflict');
    expect(retry.constraint).not.toBe('idempotency_key_payload_mismatch');
    expect(retry.skipped).toBe(true);
    // أثر واحد فقط: لا صف ثانٍ ولا نسخة ثانية.
    const rows = await env.DB.prepare(
      'SELECT COUNT(*) AS c FROM rooms WHERE local_uuid = ?'
    )
      .bind(payload.local_uuid)
      .first<{ c: number }>();
    expect(rows!.c).toBe(1);
  });
});

// ─── 2) دليل sync_log في resolvePendingReplay ────────────────────────────

/** غلاف D1: يُنفِّذ كاتباً فائزاً قبل أول batch، ويفشل أول batch تثبيت
 *  مطالبة (UPDATE idempotency_log) مرة واحدة. */
function racingDb(winner: () => Promise<void>): D1Database {
  let winnerFired = false;
  let finalizeArmed = false;
  let finalizeFailed = false;
  return new Proxy(env.DB, {
    get(target, prop) {
      if (prop === 'batch') {
        return async (statements: D1PreparedStatement[]) => {
          if (!winnerFired) {
            winnerFired = true;
            await winner();
          }
          if (finalizeArmed && !finalizeFailed) {
            finalizeFailed = true;
            throw new Error('injected claim finalize failure');
          }
          return target.batch(statements);
        };
      }
      if (prop === 'prepare') {
        return (sql: string) => {
          if (sql.startsWith('UPDATE idempotency_log')) finalizeArmed = true;
          return target.prepare(sql);
        };
      }
      const value = Reflect.get(target, prop, target);
      return typeof value === 'function' ? value.bind(target) : value;
    },
  }) as D1Database;
}

async function claimResponse(key: string): Promise<Record<string, unknown>> {
  const row = await env.DB.prepare('SELECT response FROM idempotency_log WHERE key = ?')
    .bind(key)
    .first<{ response: string }>();
  return JSON.parse(row!.response) as Record<string, unknown>;
}

describe('pending replay evidence: an update that lost to a delete', () => {
  async function createRoom(): Promise<Record<string, unknown>> {
    const payload = roomPayload({ price: 100 });
    const result = await new Database(env.DB).executeOperationAtomically(
      {
        idempotencyKey: uniqueUuid('idem'),
        entity: 'rooms',
        operation: 'create',
        data: payload,
        vectorClock: '{}',
        updatedAt: 1700000000,
      },
      'device-A'
    );
    expect(result.kind).toBe('applied');
    return payload;
  }

  it('is resolved as lost_race, never as the update that never committed', async () => {
    const p = await createRoom();
    const localUuid = p.local_uuid as string;
    const key = uniqueUuid('idem');
    const update = {
      idempotencyKey: key,
      entity: 'rooms',
      operation: 'update' as const,
      data: { ...p, price: 250 },
      vectorClock: '{"device-B":1}',
      updatedAt: 2000000000,
    };

    // الحذف الفائز يلتزم بنفس النسخة التي خطط لها التحديث (2).
    const db = new Database(
      racingDb(async () => {
        const deleted = await new Database(env.DB).executeOperationAtomically(
          {
            idempotencyKey: uniqueUuid('idem'),
            entity: 'rooms',
            operation: 'delete',
            data: { local_uuid: localUuid },
            vectorClock: '{"device-C":1}',
            updatedAt: 2000000000,
          },
          'device-C'
        );
        expect(deleted.kind).toBe('applied');
      })
    );
    const first = await db.executeOperationAtomically(update, 'device-B');
    // فشل صريح (فشل التثبيت) والمطالحة بقيت pending.
    expect(first.kind).toBe('failed');
    expect((await claimResponse(key))._idem_state).toBe('pending');

    const retry = await new Database(env.DB).executeOperationAtomically(
      update,
      'device-B'
    );
    expect(retry.kind).toBe('replayed');
    const response = (retry as { response: Record<string, unknown> }).response;
    // الصف قبر: التحديث لم يُطبَّق، ولا يجوز تأكيد نجاحه المخطَّط.
    expect(response.status).toBe('lost_race');
    const row = await roomRow(localUuid);
    expect(row!.deleted_at).not.toBeNull();
    expect(row!.price).toBe(100);
    const claim = await claimResponse(key);
    expect(claim._idem_state).toBeUndefined();
    expect(claim.status).toBe('lost_race');
    const conflicts = await env.DB.prepare(
      "SELECT COUNT(*) AS n FROM sync_conflicts WHERE entity_id = ? AND resolution = 'lost_race_optimistic_guard'"
    )
      .bind(localUuid)
      .first<{ n: number }>();
    expect(conflicts!.n).toBe(1);
  });
});

// ─── 3) الحذف الناعم عبر update ──────────────────────────────────────────

describe('soft delete via update (deleted_at in the payload)', () => {
  async function createRoom(): Promise<Record<string, unknown>> {
    const payload = roomPayload({ price: 100 });
    const created = await pushOnce(pushOp('rooms', 'create', payload));
    expect(created.success).toBe(true);
    return payload;
  }

  it('normalises a millisecond tombstone stamp to seconds and logs delete', async () => {
    const p = await createRoom();
    const localUuid = p.local_uuid as string;
    const result = await pushOnce(
      pushOp('rooms', 'update', { ...p, deleted_at: 1760000000123 }, { vectorClock: '{"device-A":2}', updatedAt: 1700000100 })
    );
    expect(result.success).toBe(true);
    expect(result.status).toBe('deleted');
    expect(result.deleted).toBe(true);

    const row = await roomRow(localUuid);
    expect(row!.deleted_at).toBe(1760000000);
    const log = await syncLogRows(localUuid);
    expect(log.map((l) => l.operation)).toEqual(['create', 'delete']);
    expect(log[1].version).toBe(row!.version);
  });

  it('stamps an unusable deleted_at with the server time instead of writing 0', async () => {
    const p = await createRoom();
    const localUuid = p.local_uuid as string;
    const result = await pushOnce(
      pushOp('rooms', 'update', { ...p, deleted_at: 0 }, { vectorClock: '{"device-A":2}', updatedAt: 1700000100 })
    );
    expect(result.success).toBe(true);
    expect(result.status).toBe('deleted');

    const row = await roomRow(localUuid);
    expect(Number(row!.deleted_at)).toBeGreaterThan(0);
    expect(Number(row!.deleted_at)).toBe(Number(row!.updated_at));
    expect((await syncLogRows(localUuid)).map((l) => l.operation)).toEqual([
      'create',
      'delete',
    ]);
  });

  it('an update without deleted_at is still an ordinary update', async () => {
    const p = await createRoom();
    const localUuid = p.local_uuid as string;
    const result = await pushOnce(
      pushOp('rooms', 'update', { ...p, price: 180 }, { vectorClock: '{"device-A":2}', updatedAt: 1700000100 })
    );
    expect(result.success).toBe(true);
    expect(result.status).toBeUndefined();
    const row = await roomRow(localUuid);
    expect(row!.deleted_at).toBeNull();
    expect(row!.price).toBe(180);
    expect((await syncLogRows(localUuid)).map((l) => l.operation)).toEqual([
      'create',
      'update',
    ]);
  });
});

// ─── 4) فهارس استعلامات السحب (migration 0021) ───────────────────────────

describe('pull query indexes (migration 0021)', () => {
  const SYNCED_TABLES = [
    'rooms', 'bookings', 'payments', 'expenses', 'employees', 'debts', 'booking_notes',
    'booking_nights', 'booking_price_adjustments', 'guest_infos', 'hotel_day_ledger',
    'shift_notes', 'cash_transactions', 'salary_cycles', 'salary_payments',
    'salary_withdrawals', 'salary_carry_over_logs', 'price_adjustments', 'audit_logs',
    'payment_voids', 'inventory_items', 'inventory_transactions', 'app_users', 'devices',
    'blacklist', 'custom_list_items',
  ];

  async function indexNames(table: string): Promise<string[]> {
    const result = await env.DB.prepare(`PRAGMA index_list(${table})`).all<{ name: string }>();
    return (result.results ?? []).map((row) => row.name);
  }

  it('every synced table carries the (updated_at, local_uuid) tie-break index and a deleted_at index', async () => {
    for (const table of SYNCED_TABLES) {
      const names = await indexNames(table);
      expect(names, table).toContain(`idx_${table}_updated_uuid`);
      expect(names.some((name) => name.endsWith('_deleted')), table).toBe(true);
    }
  });

  it('the migration is idempotent on an already-indexed database', async () => {
    const statements = migrationSql0021
      .split(';')
      .map((statement) => statement.trim())
      .filter((statement) => statement.includes('CREATE INDEX'));
    expect(statements.length).toBe(40);
    for (const statement of statements) {
      await env.DB.prepare(statement).run();
    }
    expect(await indexNames('rooms')).toContain('idx_rooms_updated_uuid');
  });
});

// ─── 5) عدّاد التاريخ المالي للموظف بصيغتي UUID ──────────────────────────

describe('employeeFinancialHistoryCount matches dashed and dashless uuids without REPLACE', () => {
  it('counts history rows stored in either uuid form', async () => {
    const dashed = '11111111-2222-3333-4444-555555555555';
    const dashless = dashed.replace(/-/g, '');
    await env.DB.prepare(
      "INSERT INTO employees (local_uuid, name, basic_salary, status, created_at, updated_at) VALUES (?, 'موظف اختبار', 1000, 'نشط', 1, 1)"
    ).bind(dashed).run();
    await env.DB.prepare(
      "INSERT INTO salary_withdrawals (local_uuid, employee_id, employee_uuid, amount, withdraw_date, created_at, updated_at) VALUES (?, 1, ?, 100, '2026-12-30', 1, 1)"
    ).bind(uniqueUuid('wd'), dashless).run();
    const db = new Database(env.DB);
    const history = await db.employeeFinancialHistoryCount(dashed);
    expect(history).not.toBeNull();
    expect(history!.withdrawals).toBe(1);
    expect(history!.cycles).toBe(0);
  });
});
