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
//   4) الإنشاء والحذف pending كالتحديث، وتعديل لاحق تجاوز طفرة
//      ملتزمة لا يردّ lost_race كاذباً (دليل sync_log)، وفشل سجل
//      التعارض مع التثبيت ذري فلا يضيع ولا يتكرر، وغياب
//      meta.changes فشل صريح لا تأكيد تخميني.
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
 * أول batch تثبيت/تصحيح مطالبة (UPDATE idempotency_log) مرة، أو
 * أول batch يحمل سجل تعارض (INSERT INTO sync_conflicts) مرة —
 * التثبيت والسجل صارا batch واحداً فالحقن على الـbatch نفسه.
 */
function faultDb(opts: {
  winner?: () => Promise<void>;
  failConflictBatch?: boolean;
}): D1Database {
  let winnerFired = false;
  let claimBatchArmed = false;
  let claimBatchFailed = false;
  let conflictBatchArmed = false;
  let conflictBatchFailed = false;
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
          if (
            opts.failConflictBatch &&
            conflictBatchArmed &&
            !conflictBatchFailed
          ) {
            conflictBatchFailed = true;
            throw new Error('injected conflict batch failure');
          }
          if (claimBatchArmed && !claimBatchFailed) {
            claimBatchFailed = true;
            throw new Error('injected claim finalize failure');
          }
          return target.batch(statements);
        };
      }
      if (prop === 'prepare') {
        return (sql: string) => {
          if (sql.startsWith('UPDATE idempotency_log')) {
            claimBatchArmed = true;
          }
          // سجل التعارض داخل batch الالتزام نفسه (last_write_wins)
          // لا يُفشَل؛ المستهدف سجل batch التثبيت وحده، ويُحضَّر
          // بعد UPDATE المطالبة فيه.
          if (sql.includes('INSERT INTO sync_conflicts') && claimBatchArmed) {
            conflictBatchArmed = true;
          }
          return wrapStatement(target.prepare(sql), sql);
        };
      }
      const value = Reflect.get(target, prop, target);
      return typeof value === 'function' ? value.bind(target) : value;
    },
  }) as D1Database;
}

/** غلاف يجرّد meta من نتائج أول batch — نتيجة لا يمكن التحقق منها. */
function metaStrippedDb(): D1Database {
  let stripped = false;
  return new Proxy(env.DB, {
    get(target, prop) {
      if (prop === 'batch') {
        return async (statements: D1PreparedStatement[]) => {
          const results = await target.batch(statements);
          if (!stripped) {
            stripped = true;
            return results.map((r) => ({ ...r, meta: {} }));
          }
          return results;
        };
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

  it('create is pending too: failed finalize is explicit, retry confirms the committed row', async () => {
    const payload = roomPayload({ price: 100 });
    const key = uniqueUuid('idem');
    const op = {
      idempotencyKey: key,
      entity: 'rooms',
      operation: 'create' as const,
      data: payload,
      vectorClock: '{}',
      updatedAt: 1700000000,
    };
    const first = await new Database(faultDb({})).executeOperationAtomically(
      op,
      'device-A'
    );
    expect(first.kind).toBe('failed');
    expect(await roomPrice(payload.local_uuid as string)).toBe(100);
    expect((await claimResponse(key))._idem_state).toBe('pending');

    const retry = await new Database(env.DB).executeOperationAtomically(
      op,
      'device-A'
    );
    expect(retry.kind).toBe('replayed');
    expect(
      (retry as { response: { status?: string } }).response.status
    ).toBeUndefined();
    expect((await claimResponse(key))._idem_state).toBeUndefined();
  });

  it('delete is pending too: failed finalize is explicit, retry confirms the tombstone', async () => {
    const p = await createRoom();
    const localUuid = p.local_uuid as string;
    const key = uniqueUuid('idem');
    const op = {
      idempotencyKey: key,
      entity: 'rooms',
      operation: 'delete' as const,
      data: { ...p },
      vectorClock: '{"device-B":1}',
      updatedAt: 2000000000,
    };
    const first = await new Database(faultDb({})).executeOperationAtomically(
      op,
      'device-B'
    );
    expect(first.kind).toBe('failed');
    const row = await env.DB.prepare(
      'SELECT deleted_at FROM rooms WHERE local_uuid = ?'
    )
      .bind(localUuid)
      .first<{ deleted_at: number | null }>();
    expect(row!.deleted_at).not.toBeNull();
    expect((await claimResponse(key))._idem_state).toBe('pending');

    const retry = await new Database(env.DB).executeOperationAtomically(
      op,
      'device-B'
    );
    expect(retry.kind).toBe('replayed');
    expect(
      (retry as { response: { status?: string } }).response.status
    ).toBe('deleted');
  });

  it('later edit superseding a committed pending mutation is not a false lost_race', async () => {
    const p = await createRoom();
    const localUuid = p.local_uuid as string;
    const key = uniqueUuid('idem');
    const first = await new Database(faultDb({})).executeOperationAtomically(
      updateOp(p, key),
      'device-B'
    );
    expect(first.kind).toBe('failed');
    expect(await roomPrice(localUuid)).toBe(250);

    // تعديل لاحق مشروع يتجاوز بصمة الانتقال في الصف.
    await env.DB.prepare(
      'UPDATE rooms SET price = 300, version = version + 1, updated_at = updated_at + 100 WHERE local_uuid = ?'
    )
      .bind(localUuid)
      .run();

    const retry = await new Database(env.DB).executeOperationAtomically(
      updateOp(p, key),
      'device-B'
    );
    expect(retry.kind).toBe('replayed');
    expect(
      (retry as { response: { status?: string } }).response.status
    ).toBeUndefined();
    expect(await roomPrice(localUuid)).toBe(300);
  });

  it('conflict-log failure is atomic with claim correction: no lost or duplicate record', async () => {
    const p = await createRoom();
    const localUuid = p.local_uuid as string;
    const key = uniqueUuid('idem');
    const db = new Database(
      faultDb({
        failConflictBatch: true,
        winner: async () => {
          await env.DB.prepare(
            'UPDATE rooms SET price = 999, version = 2, updated_at = ? WHERE local_uuid = ?'
          )
            .bind(1900000001, localUuid)
            .run();
        },
      })
    );
    const first = await db.executeOperationAtomically(updateOp(p, key), 'device-B');
    expect(first.kind).toBe('failed');
    // لا رد نهائي بلا سجل: المطالبة ما تزال pending ولا تعارض بعد.
    expect((await claimResponse(key))._idem_state).toBe('pending');
    const before = await env.DB.prepare(
      "SELECT COUNT(*) AS n FROM sync_conflicts WHERE entity_id = ? AND resolution = 'lost_race_optimistic_guard'"
    )
      .bind(localUuid)
      .first<{ n: number }>();
    expect(before!.n).toBe(0);

    const retry = await new Database(env.DB).executeOperationAtomically(
      updateOp(p, key),
      'device-B'
    );
    expect(retry.kind).toBe('replayed');
    expect(
      (retry as { response: { status?: string } }).response.status
    ).toBe('lost_race');
    const after = await env.DB.prepare(
      "SELECT COUNT(*) AS n FROM sync_conflicts WHERE entity_id = ? AND resolution = 'lost_race_optimistic_guard'"
    )
      .bind(localUuid)
      .first<{ n: number }>();
    expect(after!.n).toBe(1);
  });

  it('missing meta.changes on a guarded claim is an explicit failure, retry resolves', async () => {
    const p = await createRoom();
    const key = uniqueUuid('idem');
    const first = await new Database(metaStrippedDb()).executeOperationAtomically(
      updateOp(p, key),
      'device-B'
    );
    expect(first.kind).toBe('failed');

    const retry = await new Database(env.DB).executeOperationAtomically(
      updateOp(p, key),
      'device-B'
    );
    expect(retry.kind).toBe('replayed');
    expect(await roomPrice(p.local_uuid as string)).toBe(250);
  });

  it('createRecord missing meta.changes throws instead of confirming', async () => {
    const payload = roomPayload({ price: 100 });
    const stripped = new Proxy(env.DB, {
      get(target, prop) {
        if (prop === 'prepare') {
          return (sql: string) => {
            const stmt = target.prepare(sql);
            if (!sql.startsWith('INSERT INTO rooms')) return stmt;
            return new Proxy(stmt, {
              get(stmtTarget, stmtProp) {
                if (stmtProp === 'bind') {
                  return (...args: unknown[]) => {
                    const bound = (
                      stmtTarget.bind as (...a: unknown[]) => D1PreparedStatement
                    )(...args);
                    return new Proxy(bound, {
                      get(boundTarget, boundProp) {
                        if (boundProp === 'run') {
                          return async () => {
                            await boundTarget.run();
                            return { success: true, meta: {} };
                          };
                        }
                        const value = Reflect.get(boundTarget, boundProp, boundTarget);
                        return typeof value === 'function'
                          ? value.bind(boundTarget)
                          : value;
                      },
                    });
                  };
                }
                const value = Reflect.get(stmtTarget, stmtProp, stmtTarget);
                return typeof value === 'function' ? value.bind(stmtTarget) : value;
              },
            });
          };
        }
        const value = Reflect.get(target, prop, target);
        return typeof value === 'function' ? value.bind(target) : value;
      },
    }) as D1Database;
    await expect(
      new Database(stripped).createRecord('rooms', payload, 'device-A')
    ).rejects.toThrow('meta.changes');
  });
});
