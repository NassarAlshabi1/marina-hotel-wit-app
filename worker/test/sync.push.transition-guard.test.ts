// ═══════════════════════════════════════════════════════════════
//  sync.push.transition-guard.test.ts — حارس الانتقال transition_id
//  (2026-12-17، أمر المالك «نعم» على مقترح الصندوق الصادر المعاملاتي)
//
//  batch في D1 ذرّي لكنه لا يتفرع: كل عبارة تعمل حتى لو لم تغيّر
//  سابقتها شيئاً. كان حارس sync_log يشترط version = newVersion فقط،
//  والفائز المتزامن يرفع version إلى القيمة نفسها التي خطط لها
//  الخاسر، فيكتب الخاسر sync_log ثانياً زائفاً وسجل تعارض داخل
//  الـbatch ثم تعارض lost_race ثانياً بعد الالتزام — أثران لحدث واحد.
//
//  الحارس: serverUpdatedAt (تخصيص ذرّي فريد لكل عملية، تكتبه الطفرة
//  في updated_at) هو transition_id فعلياً؛ يُشترط في كل أثر لاحق
//  داخل الـbatch فيُغلق الخاسر دون أي سجل، ويبقى lost_race وحده.
//
//  محاكاة السباق: غلاف D1 يحقن كتابة الفائز لحظة استدعاء batch
//  الخاسر — أي بين تخطيطه والتزامه، كما يحدث فعلياً بين طلبين.
// ═══════════════════════════════════════════════════════════════

import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { Database } from '../src/database';
import { resetDb, roomPayload, uniqueUuid } from './helpers';

beforeEach(async () => {
  await resetDb();
});

/** غلاف D1 ينفّذ كتابة الفائز مرة واحدة عند أول batch (الخاسر). */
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

async function createRoom(): Promise<Record<string, unknown>> {
  const payload = roomPayload({ price: 100 });
  const db = new Database(env.DB);
  const result = await db.executeOperationAtomically(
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

async function syncLogRows(localUuid: string, operation: string) {
  const rows = await env.DB.prepare(
    'SELECT version, device_id FROM sync_log WHERE entity_id = ? AND operation = ?'
  )
    .bind(localUuid, operation)
    .all<{ version: number; device_id: string }>();
  return rows.results;
}

async function conflictResolutions(localUuid: string): Promise<string[]> {
  const rows = await env.DB.prepare(
    'SELECT resolution FROM sync_conflicts WHERE entity_id = ? ORDER BY id'
  )
    .bind(localUuid)
    .all<{ resolution: string }>();
  return rows.results.map((r) => r.resolution);
}

async function roomRow(localUuid: string): Promise<Record<string, unknown>> {
  const row = await env.DB.prepare('SELECT * FROM rooms WHERE local_uuid = ?')
    .bind(localUuid)
    .first<Record<string, unknown>>();
  expect(row).not.toBeNull();
  return row!;
}

describe('transition guard: racing update loser writes no second record', () => {
  it('winner version collision does not let the loser write sync_log or an in-batch conflict', async () => {
    const p = await createRoom();
    const localUuid = p.local_uuid as string;
    const winnerStamp = 1900000001;

    // الفائز: رفع version من 1 إلى 2 — وهي newVersion نفسها التي
    // سيخطط لها الخاسر — وكتب sync_log الخاص به.
    const loserDb = new Database(
      racingDb(async () => {
        await env.DB.prepare(
          'UPDATE rooms SET price = 999, version = 2, updated_at = ? WHERE local_uuid = ?'
        )
          .bind(winnerStamp, localUuid)
          .run();
        await env.DB.prepare(
          "INSERT INTO sync_log (entity, entity_id, operation, version, device_id, timestamp, payload) VALUES ('rooms', ?, 'update', 2, 'device-W', ?, NULL)"
        )
          .bind(localUuid, winnerStamp)
          .run();
      })
    );

    // الخاسر: ساعة متزامنة وطابع رابح، فيدخل مسار التطبيق مع سجل
    // تعارض داخل الـbatch — وهو ما يجب أن يغلقه الحارس.
    const loserKey = uniqueUuid('idem');
    const result = await loserDb.executeOperationAtomically(
      {
        idempotencyKey: loserKey,
        entity: 'rooms',
        operation: 'update',
        data: { ...p, price: 250 },
        vectorClock: '{"device-B":1}',
        updatedAt: 2000000000,
      },
      'device-B'
    );

    expect(result.kind).toBe('noop');
    // صف المطالبة كُتب بردّ النجاح المخطط قبل معرفة نتيجة السباق —
    // يجب أن يُصحَّح إلى lost_race صريح، وإلا ردّت إعادة المحاولة
    // بالمفتاح نفسه نجاحاً لم يحدث وسُلّمت العملية على الجهاز بصمت.
    expect((result as { response: { status?: string } }).response.status).toBe(
      'lost_race'
    );
    const claim = await env.DB.prepare(
      'SELECT response FROM idempotency_log WHERE key = ?'
    )
      .bind(loserKey)
      .first<{ response: string }>();
    expect(JSON.parse(claim!.response).status).toBe('lost_race');

    // إعادة المحاولة بالمفتاح نفسه: replay بردّ lost_race نفسه،
    // بلا طفرة ثانية وبلا سجل إضافي.
    const replay = await new Database(env.DB).executeOperationAtomically(
      {
        idempotencyKey: loserKey,
        entity: 'rooms',
        operation: 'update',
        data: { ...p, price: 250 },
        vectorClock: '{"device-B":1}',
        updatedAt: 2000000000,
      },
      'device-B'
    );
    expect(replay.kind).toBe('replayed');
    expect((replay as { response: { status?: string } }).response.status).toBe(
      'lost_race'
    );
    const row = await roomRow(localUuid);
    expect(row.price).toBe(999); // قيمة الفائز لم تُطمس
    expect(row.version).toBe(2);
    expect(row.updated_at).toBe(winnerStamp);

    // sync_log واحد فقط: سجل الفائز، لا سجل ثانٍ للخاسر.
    const logs = await syncLogRows(localUuid, 'update');
    expect(logs).toHaveLength(1);
    expect(logs[0].device_id).toBe('device-W');

    // تعارض واحد فقط: lost_race بعد الالتزام، لا تعارض داخل الـbatch.
    expect(await conflictResolutions(localUuid)).toEqual([
      'lost_race_optimistic_guard',
    ]);
  });

  it('racing delete loser writes no second sync_log', async () => {
    const p = await createRoom();
    const localUuid = p.local_uuid as string;
    const winnerStamp = 1900000002;

    const loserDb = new Database(
      racingDb(async () => {
        await env.DB.prepare(
          'UPDATE rooms SET deleted_at = ?, updated_at = ?, version = 2 WHERE local_uuid = ?'
        )
          .bind(winnerStamp, winnerStamp, localUuid)
          .run();
        await env.DB.prepare(
          "INSERT INTO sync_log (entity, entity_id, operation, version, device_id, timestamp, payload) VALUES ('rooms', ?, 'delete', 2, 'device-W', ?, NULL)"
        )
          .bind(localUuid, winnerStamp)
          .run();
      })
    );

    const result = await loserDb.executeOperationAtomically(
      {
        idempotencyKey: uniqueUuid('idem'),
        entity: 'rooms',
        operation: 'delete',
        data: { local_uuid: localUuid },
        vectorClock: '{"device-B":1}',
        updatedAt: 2000000000,
      },
      'device-B'
    );

    // ✅ بند 6 (2026-12-18): حذف خسر سباقاً لفائزٍ حذفه أصلاً —
    // الهدف متحقق فنجاح deleted صريح، لا lost_race ولا تعارض وهمي.
    expect(result.kind).toBe('applied');
    expect(
      (result as { response: { status?: string } }).response.status
    ).toBe('deleted');
    const row = await roomRow(localUuid);
    expect(row.deleted_at).toBe(winnerStamp);
    expect(row.version).toBe(2);

    const logs = await syncLogRows(localUuid, 'delete');
    expect(logs).toHaveLength(1);
    expect(logs[0].device_id).toBe('device-W');
    expect(await conflictResolutions(localUuid)).toEqual([]);
  });

  it('uncontested concurrent update still writes its sync_log and conflict (guard passes for the winner)', async () => {
    const p = await createRoom();
    const localUuid = p.local_uuid as string;

    const db = new Database(env.DB);
    const result = await db.executeOperationAtomically(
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

    expect(result.kind).toBe('applied');
    const row = await roomRow(localUuid);
    expect(row.price).toBe(250);
    expect(row.version).toBe(2);

    const logs = await syncLogRows(localUuid, 'update');
    expect(logs).toHaveLength(1);
    expect(logs[0].device_id).toBe('device-B');
    expect(await conflictResolutions(localUuid)).toEqual(['last_write_wins']);
  });
});
