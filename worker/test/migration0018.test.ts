import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import migrationSql0018 from '../migrations/0018_app_settings_and_data_fixes.sql?raw';
import { resetDb, schemaStatements } from './helpers';

beforeEach(resetDb);

async function applyMigration0018(): Promise<void> {
  for (const statement of schemaStatements(migrationSql0018)) {
    if (statement.toUpperCase().startsWith('PRAGMA ')) continue;
    await env.DB.prepare(statement).run();
  }
}

describe('migration 0018: data fixes remain delta-sync visible', () => {
  it('copies legacy values and bumps sync markers only for changed rows', async () => {
    const oldEpoch = 1_700_000_000;
    await env.DB.prepare(
      `INSERT INTO employees (
        local_uuid, name, basic_salary, status, employee_id, employee_i_d,
        created_at, updated_at, last_modified, last_modified_epoch, version
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    )
      .bind(
        'employee-0018-legacy',
        'Legacy Employee',
        1000,
        'active',
        null,
        'EMP-OLD-1',
        oldEpoch,
        oldEpoch,
        oldEpoch,
        oldEpoch,
        3,
      )
      .run();
    await env.DB.prepare(
      `INSERT INTO audit_logs (
        local_uuid, operation_type, action, entity_type, entity_uuid,
        performed_by, hotel_day_key, timestamp, timestamp_iso,
        created_at, updated_at, last_modified, last_modified_epoch, version
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    )
      .bind(
        'audit-0018-legacy',
        'update',
        null,
        'employees',
        'employee-0018-legacy',
        'admin',
        '2026-12-10',
        oldEpoch,
        '2023-11-14T22:13:20.000Z',
        oldEpoch,
        oldEpoch,
        oldEpoch,
        oldEpoch,
        2,
      )
      .run();

    await applyMigration0018();

    const employee = await env.DB.prepare(
      'SELECT employee_id, updated_at, last_modified, last_modified_epoch, version FROM employees WHERE local_uuid = ?',
    )
      .bind('employee-0018-legacy')
      .first<{
        employee_id: string;
        updated_at: number;
        last_modified: number;
        last_modified_epoch: number;
        version: number;
      }>();
    expect(employee?.employee_id).toBe('EMP-OLD-1');
    expect(employee?.updated_at).toBeGreaterThan(oldEpoch);
    expect(employee?.last_modified).toBe(employee?.updated_at);
    expect(employee?.last_modified_epoch).toBe(employee?.updated_at);
    expect(employee?.version).toBe(4);

    const audit = await env.DB.prepare(
      'SELECT action, updated_at, last_modified, last_modified_epoch, version FROM audit_logs WHERE local_uuid = ?',
    )
      .bind('audit-0018-legacy')
      .first<{
        action: string;
        updated_at: number;
        last_modified: number;
        last_modified_epoch: number;
        version: number;
      }>();
    expect(audit?.action).toBe('update');
    expect(audit?.updated_at).toBeGreaterThan(oldEpoch);
    expect(audit?.last_modified).toBe(audit?.updated_at);
    expect(audit?.last_modified_epoch).toBe(audit?.updated_at);
    expect(audit?.version).toBe(3);

    // إعادة التشغيل آمنة: WHERE لم تعد تطابق أي صف، فلا تتغير الطوابع مرة أخرى.
    await applyMigration0018();
    const employeeAgain = await env.DB.prepare(
      'SELECT updated_at, version FROM employees WHERE local_uuid = ?',
    )
      .bind('employee-0018-legacy')
      .first<{ updated_at: number; version: number }>();
    const auditAgain = await env.DB.prepare(
      'SELECT updated_at, version FROM audit_logs WHERE local_uuid = ?',
    )
      .bind('audit-0018-legacy')
      .first<{ updated_at: number; version: number }>();
    expect(employeeAgain).toEqual({
      updated_at: employee?.updated_at,
      version: employee?.version,
    });
    expect(auditAgain).toEqual({
      updated_at: audit?.updated_at,
      version: audit?.version,
    });
  });
});
