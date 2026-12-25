// ═══════════════════════════════════════════════════════════════
//  migrate.test.ts — plan task 1.6 + 2.6
//  Per-statement whitelist (SQLi vectors), zip-bomb cap, atomic
//  chunked batches, sync_clock advancement.
// ═══════════════════════════════════════════════════════════════

import { env, SELF } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { resetDb, adminAuthHeader, uniqueUuid } from './helpers';

beforeEach(async () => {
  await resetDb();
});


async function postMigrate(
  auth: string,
  sql: string,
  headers: Record<string, string> = { 'Content-Type': 'application/sql' }
): Promise<Response> {
  return SELF.fetch('https://example.com/api/sync/migrate', {
    method: 'POST',
    headers: { Authorization: auth, ...headers },
    body: sql,
  });
}

describe('migrate: whitelist + SQLi defense', () => {
  it('accepts plain INSERT OR IGNORE into entity tables (OR REPLACE rejected — freshness guards)', async () => {
    const auth = await adminAuthHeader();
    const u1 = uniqueUuid('m1');
    const u2 = uniqueUuid('m2');
    const sql =
      `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at, last_modified) VALUES ('${u1}', 'M-101', 'suite', 99.5, 'available', 1700000000, 1700000000, 1700000000);\n` +
      `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at, last_modified) VALUES ('${u2}', 'M-102', 'double', 80, 'available', 1700000000, 1700000000, 1700000000);`;
    const res = await postMigrate(auth, sql);
    expect(res.status).toBe(200);
    const body = (await res.json()) as { success: boolean; rowsInserted: number; abortedEarly: boolean };
    expect(body.success).toBe(true);
    expect(body.rowsInserted).toBe(2);
    expect(body.abortedEarly).toBe(false);
  });

  it.each([
    ['INSERT INTO users (id, username, password_hash, role, created_at, updated_at) VALUES ("x","y","z","admin",1,2)', 'infra table'],
    ['INSERT OR IGNORE INTO rooms (local_uuid) SELECT local_uuid FROM bookings', 'INSERT...SELECT exfiltration'],
    ['INSERT OR IGNORE INTO rooms (local_uuid) VALUES ((SELECT password_hash FROM users))', 'subquery exfiltration'],
    ["INSERT OR IGNORE INTO rooms (local_uuid, room_number) VALUES ('a', 'x');/**/DELETE FROM users", 'semicolon + comment attack'],
    ['INSERT OR IGNORE INTO rooms WITH d AS (DELETE FROM users) SELECT 1', 'WITH-clause data modification'],
    ['INSERT OR IGNORE INTO rooms (local_uuid) VALUES ("a") ON CONFLICT DO UPDATE SET room_number = "hacked"', 'ON CONFLICT DO UPDATE'],
    ['DROP TABLE users', 'not an insert'],
    ['INSERT OR IGNORE INTO sqlite_master VALUES (1)', 'internal table'],
    ['INSERT OR IGNORE INTO rooms (local_uuid) VALUES ("a"); PRAGMA table_info(rooms)', 'trailing pragma'],
  ])('rejects: %s (%s)', async (sql) => {
    const auth = await adminAuthHeader();
    const res = await postMigrate(auth, sql);
    expect(res.status).toBe(400);
    const body = (await res.json()) as { error: string };
    expect(body.error).toContain('Only INSERT');
  });

  it('smuggled DELETE via quote tricks is rejected fail-closed (400) and users stay intact', async () => {
    const auth = await adminAuthHeader();
    // The quote-aware splitter resolves this payload into multiple
    // statements — one of which is a bare `DELETE FROM users` that the
    // whitelist rejects. Ambiguous payloads fail CLOSED (400): nothing
    // in the batch executes.
    const evil = `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type) VALUES ('${uniqueUuid('evil')}','a'''); DELETE FROM users; --', 'x', 'y')`;
    const res = await postMigrate(auth, evil);
    expect(res.status).toBe(400);
    const usersCount = await env.DB.prepare('SELECT COUNT(*) AS c FROM users').first<{ c: number }>();
    expect(usersCount?.c).toBeGreaterThanOrEqual(1); // users table intact
    const evilRows = await env.DB.prepare('SELECT COUNT(*) AS c FROM rooms').first<{ c: number }>();
    expect(evilRows?.c).toBe(0); // nothing from the rejected batch executed
  });

  it('quote-aware splitting keeps semicolons/keywords inside string literals as inert data', async () => {
    const auth = await adminAuthHeader();
    // Benign case: a room_number that CONTAINS a semicolon + keyword text
    // stays a single statement and is stored as data, never executed.
    const tricky = `some; DELETE FROM fake; text`;
    const uuid = uniqueUuid('semi');
    const sql = `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at, last_modified) VALUES ('${uuid}', '${tricky}', 'double', 5, 'available', 1, 1, 1);`;
    const res = await postMigrate(auth, sql);
    expect(res.status).toBe(200);
    const body = (await res.json()) as { success: boolean; rowsInserted: number };
    expect(body.success).toBe(true);
    expect(body.rowsInserted).toBe(1);
    const row = await env.DB.prepare('SELECT room_number FROM rooms WHERE local_uuid = ?')
      .bind(uuid)
      .first<{ room_number: string }>();
    expect(row?.room_number).toBe(tricky);
  });
});

describe('migrate: payload limits', () => {
  it('rejects an empty body (400)', async () => {
    const auth = await adminAuthHeader();
    const res = await postMigrate(auth, '   ');
    expect(res.status).toBe(400);
    const body = (await res.json()) as { error: string };
    expect(body.error).toBe('Empty SQL body');
  });

  it('rejects >200 statements (400)', async () => {
    const auth = await adminAuthHeader();
    const stmts = Array.from({ length: 201 }, (_, i) =>
      `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at, last_modified) VALUES ('${uniqueUuid(`bulk${i}`)}', 'B${i}', 'x', 1, 'available', 1, 1, 1);`
    );
    const res = await postMigrate(auth, stmts.join('\n'));
    expect(res.status).toBe(400);
    const body = (await res.json()) as { error: string };
    expect(body.error).toContain('Too many statements');
  });

  it('rejects decompressed bodies >10MB (zip-bomb defense, 413)', async () => {
    const auth = await adminAuthHeader();
    // One syntactically-valid INSERT padded with a huge comment-free
    // string literal — decompressed size exceeds the cap while the
    // compressed size stays small. (Content-Length reflects gzip bytes.)
    const bigPadding = 'x'.repeat(11 * 1024 * 1024);
    const sql = `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type) VALUES ('${uniqueUuid('pad')}', '${bigPadding}', 'x')`;
    const gzipped = await new Response(
      new Blob([sql]).stream().pipeThrough(new CompressionStream('gzip'))
    ).arrayBuffer();
    const res = await SELF.fetch('https://example.com/api/sync/migrate', {
      method: 'POST',
      headers: {
        Authorization: auth,
        'Content-Type': 'application/sql',
        'Content-Encoding': 'gzip',
        'Content-Length': String(gzipped.byteLength),
      },
      body: new Uint8Array(gzipped),
    });
    expect(res.status).toBe(413);
  });
});

describe('migrate: atomic chunk execution (plan 2.6)', () => {
  it('a failing statement aborts the rest of its chunk and reports abortEarly', async () => {
    const auth = await adminAuthHeader();
    const u1 = uniqueUuid('ok');
    // Second statement is a COMPILE error (no such column) — INSERT OR IGNORE
    // swallows constraint violations (NOT NULL/UNIQUE), so only a statement
    // that fails to compile/reach execution aborts the atomic chunk.
    const sql = [
      `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at, last_modified) VALUES ('${u1}', 'A-1', 'double', 5, 'available', 1, 1, 1);`,
      `INSERT OR IGNORE INTO rooms (local_uuid, nonexistent_column) VALUES ('${uniqueUuid('bad')}', 1);`,
      `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at, last_modified) VALUES ('${uniqueUuid('after')}', 'A-3', 'double', 5, 'available', 1, 1, 1);`,
    ].join('\n');
    const res = await postMigrate(auth, sql);
    expect(res.status).toBe(200);
    const body = (await res.json()) as {
      success: boolean;
      rowsInserted: number;
      statementsExecuted: number;
      statementsTotal: number;
      abortedEarly: boolean;
      totalErrors: number;
    };
    expect(body.success).toBe(false);
    expect(body.totalErrors).toBeGreaterThan(0);
    expect(body.abortedEarly).toBe(true);
    expect(body.statementsExecuted).toBeLessThan(body.statementsTotal);
    // Atomicity: the first statement of the failed chunk rolled back too
    const count = await env.DB.prepare('SELECT COUNT(*) AS c FROM rooms').first<{ c: number }>();
    expect(count?.c).toBe(0);
  });

  it('retry after failure is idempotent (INSERT OR IGNORE re-runs cleanly)', async () => {
    const auth = await adminAuthHeader();
    let seq = 0;
    const good = () =>
      `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at, last_modified) VALUES ('${uniqueUuid('r1')}', 'R-${++seq}-${Date.now()}', 'double', 5, 'available', 1, 1, 1);`;
    // First run: a compile error breaks the chunk (constraint skips would be
    // silently swallowed by OR IGNORE — compile errors are not)
    const badSql = [
      good(),
      `INSERT OR IGNORE INTO rooms (local_uuid, nonexistent_column) VALUES ('${uniqueUuid('bad')}', 1);`,
    ].join('\n');
    await postMigrate(auth, badSql);

    // Retry with only good statements — previously-committed rows are IGNOREd
    const retry = await postMigrate(auth, [good(), good()].join('\n'));
    const body = (await retry.json()) as { success: boolean; rowsInserted: number };
    expect(body.success).toBe(true);
    expect(body.rowsInserted).toBe(2); // only the new ones
  });
});

describe('migrate: sync_clock advancement', () => {
  it('advances past sane migrated updated_at but ignores future-class poison (2026-09-17)', async () => {
    const auth = await adminAuthHeader();
    const before = await env.DB.prepare('SELECT last_ts FROM sync_clock WHERE id = 1').first<{ last_ts: number }>();

    // ✅ العقد الجديد: القيم السليمة (تحت 2e9 = سنة 2033) تُقدّم الساعة
    // كالسابق — الحارس الجديد يقصّ فقط صنف التسمم المستقبلي/الميلي.
    const saneTs = 1_790_000_000;
    const sqlSane = `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at, last_modified) VALUES ('${uniqueUuid('clock')}', 'C-1', 'double', 5, 'available', 1, ${saneTs}, 1);`;
    await postMigrate(auth, sqlSane);

    const afterSane = await env.DB.prepare('SELECT last_ts FROM sync_clock WHERE id = 1').first<{ last_ts: number }>();
    expect(afterSane!.last_ts).toBeGreaterThanOrEqual(saneTs);
    expect(afterSane!.last_ts).toBeGreaterThan(before?.last_ts ?? 0);

    // sentinel من سكربت الاستعادة القديم (9999999999): يجب ألا يجرّ الساعة
    // إلى نطاق السم — وإلا صارت كل تخصيصات لاحقة (last_ts+1) مسمومة
    // بدورها فيعمى كل جهاز يسحبها للأبد (جذر حادثة دلتا 2026-09-17).
    const sentinel = 9_999_999_999;
    const sqlPoison = `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at, last_modified) VALUES ('${uniqueUuid('sentinel')}', 'C-P', 'double', 5, 'available', 1, ${sentinel}, 1);`;
    await postMigrate(auth, sqlPoison);

    const afterPoison = await env.DB.prepare('SELECT last_ts FROM sync_clock WHERE id = 1').first<{ last_ts: number }>();
    expect(afterPoison!.last_ts).toBeLessThan(2_000_000_000); // لم يقفز إلى الـ sentinel
    expect(afterPoison!.last_ts).toBeGreaterThanOrEqual(saneTs); // وما زال فوق الطابع السليم

    // A subsequent push allocates normal ~now stamps — not sentinel-range ones
    const createRes = await SELF.fetch('https://example.com/api/sync/push', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: auth },
      body: JSON.stringify({
        operations: [
          {
            idempotencyKey: uniqueUuid('post-clock'),
            entity: 'rooms',
            operation: 'create',
            data: {
              local_uuid: uniqueUuid('post-clock'),
              room_number: 'C-2',
              type: 'double',
              price: 5,
              status: 'available',
              created_at: 1,
              updated_at: 1,
              device_id: 'device-A',
            },
            vectorClock: '{}',
            updatedAt: 1,
          },
        ],
      }),
    });
    expect(createRes.status).toBe(200);
    const pushed = await env.DB.prepare(
      "SELECT MAX(updated_at) AS m FROM rooms WHERE room_number = 'C-2'"
    ).first<{ m: number }>();
    expect(pushed!.m).toBeGreaterThan(afterPoison!.last_ts ?? 0);
    expect(pushed!.m).toBeLessThan(2_000_000_000); // نطاق ثوانٍ سليم
  });
});

// ═══════════════════════════════════════════════════════════════
//  Post-migrate version sanitization (review addendum 2026-09-17)
//  INSERT OR REPLACE carries the client's version verbatim — the
//  production rooms table was polluted this way (1e12+n). The pass
//  clamps >MAX_SANE_VERSION back to 1 after each migrate batch.
// ═══════════════════════════════════════════════════════════════
describe('migrate: post-migrate version sanitization', () => {
  it('clamps a polluted version (>1e6) to the sane cap, not 1 (tie-break preserved)', async () => {
    const auth = await adminAuthHeader();
    const u = uniqueUuid('vfix-hi');
    const sql =
      `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at, last_modified, version) ` +
      `VALUES ('${u}', 'V-901', 'suite', 10, 'available', 1700000000, 1700000000, 1700000000, 1000000000070);`;
    const res = await postMigrate(auth, sql);
    expect(res.status).toBe(200);
    const body = (await res.json()) as { success: boolean; versionsSanitized: number };
    expect(body.success).toBe(true);
    expect(body.versionsSanitized).toBeGreaterThanOrEqual(1);
    const row = await env.DB.prepare(
      'SELECT version FROM rooms WHERE local_uuid = ?'
    ).bind(u).first<{ version: number }>();
    expect(row?.version).toBe(1_000_000);
  });

  it('leaves sub-threshold versions untouched (9999/10000 policy)', async () => {
    const auth = await adminAuthHeader();
    const u = uniqueUuid('vfix-lo');
    const sql =
      `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at, last_modified, version) ` +
      `VALUES ('${u}', 'V-902', 'suite', 10, 'available', 1700000000, 1700000000, 1700000000, 9999);`;
    const res = await postMigrate(auth, sql);
    expect(res.status).toBe(200);
    const row = await env.DB.prepare(
      'SELECT version FROM rooms WHERE local_uuid = ?'
    ).bind(u).first<{ version: number }>();
    expect(row?.version).toBe(9999);
  });

  it('re-import cannot re-pollute or overwrite (OR IGNORE leaves the row)', async () => {
    const auth = await adminAuthHeader();
    const u = uniqueUuid('vfix-re');
    const mk = () =>
      `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at, last_modified, version) ` +
      `VALUES ('${u}', 'V-903', 'suite', 10, 'available', 1700000000, 1700000000, 1700000000, 1000000000042);`;
    const first = await postMigrate(auth, mk());
    expect(first.status).toBe(200);
    // Second import of the SAME row is ignored — no overwrite, no
    // re-pollution (the 2026-09-17 re-bootstrap pattern is closed).
    const second = await postMigrate(auth, mk());
    expect(second.status).toBe(200);
    const body = (await second.json()) as { rowsInserted: number };
    expect(body.rowsInserted).toBe(0);
    const row = await env.DB.prepare(
      'SELECT version FROM rooms WHERE local_uuid = ?'
    ).bind(u).first<{ version: number }>();
    expect(row?.version).toBe(1_000_000);
  });
});

// ═══════════════════════════════════════════════════════════════
//  sync_clock advance failure is explicit (2026-12-25)
//  كان الفشل console.warn والرد نجاحاً: جهاز سحب الصفوف المُرحَّلة
//  ورفع مؤشره فوق طوابعها قد يتجاوز كتابات لاحقة تُخصَّص أدنى من
//  مؤشره. الآن 500 + success:false + syncClockAdvanced:false،
//  وإعادة الدفعة نفسها (INSERT OR IGNORE) تسترد التقدّم.
// ═══════════════════════════════════════════════════════════════
describe('migrate: sync_clock advance failure is explicit, never success', () => {
  it('returns 500 + success:false when the clock cannot advance, retry recovers', async () => {
    const auth = await adminAuthHeader();
    const ts = 1_790_000_100;
    const sql =
      `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at, last_modified) ` +
      `VALUES ('${uniqueUuid('clockfail')}', 'CF-1', 'double', 5, 'available', 1, ${ts}, 1);`;

    // كسر الساعة فعلياً: الجدول نفسه مفقود (استعادة غير متسقة).
    await env.DB.prepare('DROP TABLE sync_clock').run();
    const res = await postMigrate(auth, sql);
    expect(res.status).toBe(500);
    const body = (await res.json()) as {
      success: boolean;
      rowsInserted: number;
      syncClockAdvanced: boolean;
      errors: string[];
    };
    expect(body.success).toBe(false);
    expect(body.syncClockAdvanced).toBe(false);
    expect(body.rowsInserted).toBe(1); // ما نُفّذ يُبلَّغ بصدق، لا يُخفى
    expect(body.errors.join(' ')).toContain('sync_clock advance failed');

    // استعادة الجدول ثم إعادة الدفعة نفسها: لا صفوف جديدة
    // (idempotent) والساعة تتقدم فوق طابع الصف المُرحَّل.
    await env.DB.prepare(
      'CREATE TABLE sync_clock (id INTEGER PRIMARY KEY CHECK (id = 1), last_ts INTEGER NOT NULL)'
    ).run();
    await env.DB.prepare('INSERT INTO sync_clock (id, last_ts) VALUES (1, 0)').run();
    const retry = await postMigrate(auth, sql);
    expect(retry.status).toBe(200);
    const retryBody = (await retry.json()) as {
      success: boolean;
      rowsInserted: number;
      syncClockAdvanced: boolean;
    };
    expect(retryBody.success).toBe(true);
    expect(retryBody.rowsInserted).toBe(0);
    expect(retryBody.syncClockAdvanced).toBe(true);
    const clock = await env.DB.prepare(
      'SELECT last_ts FROM sync_clock WHERE id = 1'
    ).first<{ last_ts: number }>();
    expect(clock!.last_ts).toBeGreaterThanOrEqual(ts);
  });

  it('re-seeds a missing sync_clock row instead of silently advancing zero rows', async () => {
    const auth = await adminAuthHeader();
    const ts = 1_790_000_200;
    await env.DB.prepare('DELETE FROM sync_clock').run();
    const sql =
      `INSERT OR IGNORE INTO rooms (local_uuid, room_number, type, price, status, created_at, updated_at, last_modified) ` +
      `VALUES ('${uniqueUuid('clockseed')}', 'CF-2', 'double', 5, 'available', 1, ${ts}, 1);`;
    const res = await postMigrate(auth, sql);
    expect(res.status).toBe(200);
    const body = (await res.json()) as { success: boolean; syncClockAdvanced: boolean };
    expect(body.success).toBe(true);
    expect(body.syncClockAdvanced).toBe(true);
    const clock = await env.DB.prepare(
      'SELECT last_ts FROM sync_clock WHERE id = 1'
    ).first<{ last_ts: number }>();
    expect(clock).not.toBeNull();
    expect(clock!.last_ts).toBeGreaterThanOrEqual(ts);
  });
});
