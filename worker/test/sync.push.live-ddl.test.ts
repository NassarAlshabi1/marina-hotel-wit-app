// ═══════════════════════════════════════════════════════════════
//  sync.push.live-ddl.test.ts — 2027-01-02
//  «اكتمال الإنشاء تحت مخطط الإنتاج: last_modified ختمٌ لا طلب»
//
//  Production D1 defines `last_modified INTEGER NOT NULL` with NO default in
//  all 24 synced tables, while schema.sql (the test DB) gives it `DEFAULT 0`.
//  The create-completeness check reads `PRAGMA table_info` of the database it
//  runs against, so in production it demanded `last_modified` from every
//  client create while no test ever saw it. The Android app serialises domain
//  models for 12+ entities (expenses, salary_withdrawals, bookings, guest_infos,
//  …) and no domain model carries lastModified, so each such create was buried
//  as `Invalid <entity>.last_modified: required field missing on create`
//  (device report 2027-01-02 03:26: a salary expense and its withdrawal).
//
//  last_modified is a stamp the server writes itself (createRecord stamps `now`
//  when absent, updates always restamp), so it is a server-stamped column and
//  never a client obligation.
// ═══════════════════════════════════════════════════════════════

import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { SYNC_ENTITY_TABLES, type PushOperation } from '../src/database';
import { validatePushSemantics, type PushSemanticContext } from '../src/push-semantics';
import {
  adminAuthHeader,
  pushOp,
  pushOperations,
  resetDb,
  uniqueUuid,
  type PushResponseBody,
} from './helpers';

interface ColumnMeta {
  name: string;
  type: string;
  notnull: number;
  dflt_value: unknown;
  pk: number;
}

/** Device from the 2027-01-02 report; only its id shape is reused. */
const DEVICE = 'cf_dev_1798841026743';

/**
 * Rebuilds `table` the way production D1 defines it: `last_modified NOT NULL`
 * with no default. The stored CREATE text is rewritten in place and the
 * table's indexes/triggers are restored after the drop.
 */
async function rebuildWithProductionDdl(table: string): Promise<void> {
  const row = await env.DB
    .prepare("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?")
    .bind(table)
    .first<{ sql: string }>();
  if (!row?.sql) throw new Error(`no CREATE statement for ${table}`);
  const productionSql = row.sql.replace(
    /(last_modified\s+INTEGER\s+NOT NULL)\s+DEFAULT\s+0\b/gi,
    '$1'
  );
  if (productionSql === row.sql) return; // already the production shape
  const dependents = (
    await env.DB
      .prepare(
        "SELECT sql FROM sqlite_master WHERE tbl_name = ? AND type IN ('index', 'trigger') AND sql IS NOT NULL"
      )
      .bind(table)
      .all<{ sql: string }>()
  ).results;
  await env.DB.prepare(`DROP TABLE ${table}`).run();
  await env.DB.prepare(productionSql).run();
  for (const { sql } of dependents) await env.DB.prepare(sql).run();
}

async function stampedRow(table: string, localUuid: string) {
  return env.DB
    .prepare(`SELECT last_modified, last_modified_epoch FROM ${table} WHERE local_uuid = ?`)
    .bind(localUuid)
    .first<{ last_modified: number; last_modified_epoch: number }>();
}

describe('create completeness under the production DDL', () => {
  beforeEach(resetDb);

  it('never asks any entity create for last_modified', async () => {
    // Every synced table exactly as production defines it.
    for (const table of SYNC_ENTITY_TABLES) await rebuildWithProductionDdl(table);
    const ctx: PushSemanticContext = {
      db: env.DB,
      batchTargets: new Map(),
      batchData: [],
      failedIndexes: new Set(),
      hasActor: false,
    };
    // Stamps the server owns; deliberately absent from the payload below.
    const serverStamps = new Set([
      'id', 'local_uuid', 'server_id', 'created_at', 'updated_at',
      'last_modified', 'last_modified_epoch',
    ]);
    let checked = 0;
    for (const entity of SYNC_ENTITY_TABLES) {
      const columns = (
        await env.DB.prepare(`PRAGMA table_info(${entity})`).all<ColumnMeta>()
      ).results;
      // A client that sends every business column it must send, and no stamp.
      const data: Record<string, unknown> = { local_uuid: uniqueUuid('live') };
      for (const col of columns) {
        if (col.pk || col.notnull !== 1 || col.dflt_value !== null) continue;
        if (serverStamps.has(col.name)) continue;
        data[col.name] = /INT|REAL|NUM|BOOL/i.test(col.type ?? '') ? 1 : 'x';
      }
      const error = await validatePushSemantics(
        { entity, operation: 'create', data } as unknown as PushOperation,
        ctx
      );
      // Dummy values may fail other semantic rules; the stamp must never be one of them.
      expect(error ?? '', `${entity}: ${error ?? ''}`).not.toMatch(/last_modified/);
      checked += 1;
    }
    expect(checked).toBeGreaterThan(20);
  });

  it('accepts the salary expense + withdrawal exactly as the device serialises them', async () => {
    for (const table of ['employees', 'expenses', 'salary_withdrawals']) {
      await rebuildWithProductionDdl(table);
    }
    const auth = await adminAuthHeader();
    const employeeUuid = uniqueUuid('emp');
    const expenseUuid = uniqueUuid('exp');
    const withdrawalUuid = uniqueUuid('wd');
    const now = 1798849588;

    // employees too is pushed as a domain model (no last_modified anywhere).
    const employee = await pushOperations(auth, [
      pushOp('employees', 'create', {
        local_uuid: employeeUuid, name: 'محمد احمد', position: 'موظف', phone: '',
        hire_date: '2026-01-01', status: 'active', basic_salary: 100_000,
        created_at: now, updated_at: now, version: 1,
        origin: 'local', vector_clock: `{"${DEVICE}":1}`,
      }, { deviceId: DEVICE }),
    ]);
    const employeeBody = (await employee.json()) as PushResponseBody;
    expect(employeeBody.summary.failed, JSON.stringify(employeeBody.results)).toBe(0);
    expect(Number((await stampedRow('employees', employeeUuid))?.last_modified)).toBeGreaterThan(1_700_000_000);

    // The two buried rows of the report: wire shape after the app's normalisation
    // (snake_case stamps added, last_modified absent), same batch, withdrawal first.
    const res = await pushOperations(auth, [
      pushOp('salary_withdrawals', 'create', {
        amount: 6000, created_at: now, deleted_at: null, description: '', device_id: '',
        employee_id: 10, employee_name: 'محمد احمد', employee_uuid: employeeUuid,
        expense_id: null, expense_uuid: expenseUuid, hotel_day_key: '2027-01-01',
        local_uuid: withdrawalUuid, reason: `expense_uuid:${expenseUuid}`, recorder_name: null,
        updated_at: now, version: 1, withdraw_date: '2027-01-01', withdrawal_type: 'سحب راتب',
        vector_clock: `{"${DEVICE}":1}`,
      }, { deviceId: DEVICE }),
      pushOp('expenses', 'create', {
        amount: 6000, category_uuid: null, created_at: now, date: '2027-01-01', deleted_at: null,
        description: '', employee_uuid: employeeUuid, expense_kind: 'salary_withdrawal',
        expense_type: 'سحب راتب', hotel_day_key: '2027-01-01', is_auto_generated: 0,
        local_uuid: expenseUuid, related_id: 10, updated_at: now, version: 1,
        withdrawal_uuid: null, vector_clock: `{"${DEVICE}":2}`,
      }, { deviceId: DEVICE }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.failed, JSON.stringify(body.results)).toBe(0);
    expect(body.results.map((r) => r.success)).toEqual([true, true]);

    // The server stamped what the client did not send — in seconds, never zero-filled.
    const withdrawal = await stampedRow('salary_withdrawals', withdrawalUuid);
    const expense = await stampedRow('expenses', expenseUuid);
    expect(Number(withdrawal?.last_modified)).toBeGreaterThan(1_700_000_000);
    expect(Number(expense?.last_modified)).toBeGreaterThan(1_700_000_000);
  });
});
