// ═══════════════════════════════════════════════════════════════
//  sync.push.ack-after-commit.test.ts — التأكيد بعد التزام D1 فقط
//  (2026-12-24)
//
//  الخطر: تأكيد رفع يصل العميل قبل التزام الكتابة في D1 (وعد عائم،
//  waitUntil، أو مطالبة idempotency تحمل رد نجاح نهائياً قبل معرفة
//  نتيجة طفرة محروسة) يجعل العميل يحذف صف outbox لم يصل أبداً.
//  هذه الاختبارات تثبت:
//   1) لا نتيجة قبل اكتمال batch المؤجل عمداً.
//   2) خسارة سباق + فشل تصحيح المطالبة ⇒ فشل صريح أولاً، وإعادة
//      المحاولة بالمفتاح نفسه lost_race لا نجاح لم يحدث.
//   3) نجاح الطفرة + فشل تثبيت الرد ⇒ فشل صريح أولاً، وإعادة
//      المحاولة تؤكد النجاح من بصمة الانتقال في الصف الملتزم.
// ═══════════════════════════════════════════════════════════════

import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { Database } from '../src/database';
import { resetDb, roomPayload, uniqueUuid } from './helpers';

beforeEach(async () => {
  await resetDb();
});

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

function updateOp(p: Record<string, unknown>, key: string) {
  return {
    idempotencyKey: key,
    entity: 'rooms',
    operation: 'update' as const,
    data: { ...p, price: 250 },
    vectorClock: '{"device-B":1}',
    updatedAt: 2000000000,
  };
}

/** غلاف D1: batch الأول ينتظر بوابة يفتحها الاختبار. */
function gatedBatchDb(gate: Promise<void>): D1Database {
  let gated = false;
  return new Proxy(env.DB, {
    get(target, prop) {
      if (prop === 'batch') {
        return async (statements: D1PreparedStatement[]) => {
          if (!gated) {
            gated = true;
            await gate;
          }
          return target.batch(statements);
        };
      }
      const value = Reflect.get(target, prop, target);
      return typeof value === 'function' ? value.bind(target) : value;
    },
  }) as D1Database;
}

/**
 * غلاف D1 مركّب: حقن كتابة فائز عند أول batch (اختياري) + إفشال
 * أول UPDATE على idempotency_log (تصحيح/تثبيت المطالبة) مرة واحدة.
 */
function faultDb(opts: { winner?: () => Promise<void> }): D1Database {
  let winnerFired = false;
  let claimUpdateFailed = false;
  const wrapStatement = (
    stmt: D1PreparedStatement,
    sql: string
  ): D1PreparedStatement =>
    new Proxy(stmt, {
      get(target, prop) {
        if (prop === 'bind') {
          return (...args: unknown[]) =>
            wrapStatement(
              (target.bind as (...a: unknown[]) => D1PreparedStatement)(
                ...args
              ),
              sql
            );
        }
        if (
          prop === 'run' &&
          sql.startsWith('UPDATE idempotency_log') &&
          !claimUpdateFailed
        ) {
          return async () => {
            claimUpdateFailed = true;
            throw new Error('injected claim update failure');
          };
        }
        const value = Reflect.get(target, prop, target);
        return typeof value === 'function' ? value.bind(target) : value;
      },
    }) as D1PreparedStatement;
  return new Proxy(env.DB, {
    get(target, prop) {
      if (prop === 'batch') {
        return async (statements: D1PreparedStatement[]) => {
          if (opts.winner && !winnerFired) {
            winnerFired = true;
            await opts.winner();
          }
          return target.batch(statements);
        };
      }
      if (prop === 'prepare') {
        return (sql: string) => wrapStatement(target.prepare(sql), sql);
      }
      const value = Reflect.get(target, prop, target);
      return typeof value === 'function' ? value.bind(target) : value;
    },
  }) as D1Database;
}

async function claimResponse(key: string): Promise<Record<string, unknown>> {
  const claim = await env.DB.prepare(
    'SELECT response FROM idempotency_log WHERE key = ?'
  )
    .bind(key)
    .first<{ response: string }>();
  expect(claim).not.toBeNull();
  return JSON.parse(claim!.response) as Record<string, unknown>;
}

async function roomPrice(localUuid: string): Promise<number> {
  const row = await env.DB.prepare(
    'SELECT price FROM rooms WHERE local_uuid = ?'
  )
    .bind(localUuid)
    .first<{ price: number }>();
  return Number(row!.price);
}

describe('push ack only after D1 commit', () => {
  it('no result while the commit batch is still delayed', async () => {
    const p = await createRoom();
    let release!: () => void;
    const gate = new Promise<void>((resolve) => {
      release = resolve;
    });
    const db = new Database(gatedBatchDb(gate));
    let settled = false;
    const pending = db
      .executeOperationAtomically(updateOp(p, uniqueUuid('idem')), 'device-B')
      .then((r) => {
        settled = true;
        return r;
      });
    // مهلة كافية لأي مسار غير منتظَر أن يخرج بنتيجة مبكرة.
    await new Promise((resolve) => setTimeout(resolve, 50));
    expect(settled).toBe(false);
    release();
    const result = await pending;
    expect(result.kind).toBe('applied');
    expect(await roomPrice(p.local_uuid as string)).toBe(250);
  });

  it('lost race + failed claim correction: explicit failure, retry is lost_race not false success', async () => {
    const p = await createRoom();
    const localUuid = p.local_uuid as string;
    const key = uniqueUuid('idem');
    const db = new Database(
      faultDb({
        winner: async () => {
          await env.DB.prepare(
            'UPDATE rooms SET price = 999, version = 2, updated_at = ? WHERE local_uuid = ?'
          )
            .bind(1900000001, localUuid)
            .run();
        },
      })
    );
    const first = await db.executeOperationAtomically(
      updateOp(p, key),
      'device-B'
    );
    // لا تأكيد نجاح: التصحيح فشل فالنتيجة فشل صريح يبقي outbox.
    expect(first.kind).toBe('failed');
    expect((await claimResponse(key))._idem_state).toBe('pending');

    const retry = await new Database(env.DB).executeOperationAtomically(
      updateOp(p, key),
      'device-B'
    );
    expect(retry.kind).toBe('replayed');
    expect(
      (retry as { response: { status?: string } }).response.status
    ).toBe('lost_race');
    expect(await roomPrice(localUuid)).toBe(999);
    const claim = await claimResponse(key);
    expect(claim.status).toBe('lost_race');
    expect(claim._idem_state).toBeUndefined();
    const conflicts = await env.DB.prepare(
      "SELECT COUNT(*) AS n FROM sync_conflicts WHERE entity_id = ? AND resolution = 'lost_race_optimistic_guard'"
    )
      .bind(localUuid)
      .first<{ n: number }>();
    expect(conflicts!.n).toBe(1);
  });

  it('applied mutation + failed claim finalize: explicit failure, retry confirms from transition fingerprint', async () => {
    const p = await createRoom();
    const localUuid = p.local_uuid as string;
    const key = uniqueUuid('idem');
    const db = new Database(faultDb({}));
    const first = await db.executeOperationAtomically(
      updateOp(p, key),
      'device-B'
    );
    expect(first.kind).toBe('failed');
    // الطفرة التزمت فعلاً رغم فشل التثبيت.
    expect(await roomPrice(localUuid)).toBe(250);
    expect((await claimResponse(key))._idem_state).toBe('pending');

    const retry = await new Database(env.DB).executeOperationAtomically(
      updateOp(p, key),
      'device-B'
    );
    expect(retry.kind).toBe('replayed');
    expect(
      (retry as { response: { status?: string } }).response.status
    ).toBeUndefined();
    expect(await roomPrice(localUuid)).toBe(250);
    const claim = await claimResponse(key);
    expect(claim._idem_state).toBeUndefined();
    expect(claim.status).toBeUndefined();
  });
});
