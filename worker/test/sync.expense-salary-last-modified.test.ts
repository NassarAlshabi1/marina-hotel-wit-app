import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { adminAuthHeader, pushOp, pushOperations, resetDb } from './helpers';

// ✅ جذري — تشخيص بلاغ مستخدم حقيقي ("مزامنة المصروفات ومصروفات
// الرواتب لا تعمل") مدعوم بتقرير تعارضات/دفن فعلي بتاريخ 2027-01-02:
// كل إنشاء `expenses`/`salary_withdrawals` من Android يُدفن بـ
// `validation_error: Invalid <table>.last_modified: required field
// missing on create` لأن الحمولة السلكية الفعلية (PushWireContract)
// لا تحمل مفتاح last_modified إطلاقاً — النماذج المجالية
// (Expense/SalaryWithdrawal) لا تملك الحقل أصلاً، فقط كيانات Room
// المحلية. الخادم (createRecord, database.ts) يملأ `last_modified`/
// `created_at_epoch`/`last_modified_epoch` دوماً حين تغيب — بلا شرط —
// فالفحص المسبق في push-semantics.ts كان زائداً ويعتمد هشاً على
// `dflt_value` الحي من PRAGMA بدل مطابقة سلوك الخادم الفعلي.
//
// هذا الاختبار يكرر حرفياً شكل حمولة Android (بلا last_modified) على
// /api/sync/push الحقيقي لإثبات أن الإنشاء ينجح الآن بدل أن يُدفن.

const EMPLOYEE_UUID = '33333333-3333-4333-8333-333333333333';
const EXPENSE_UUID = '11111111-1111-4111-8111-111111111111';
const WITHDRAWAL_UUID = '22222222-2222-4222-8222-222222222222';

beforeEach(async () => {
  await resetDb();
  await env.DB.prepare(
    `INSERT INTO employees (local_uuid, name, basic_salary, position, hire_date, status, created_at, updated_at)
     VALUES (?, 'محمد احمد', 1000, 'موظف', '2026-01-01', 'active', 1700000000, 1700000000)`
  )
    .bind(EMPLOYEE_UUID)
    .run();
});

/**
 * يُعيد بناء الجدول بنفس أعمدة `schema.sql` الحالية لكنه يُسقط
 * `DEFAULT 0` عن `last_modified` فقط — يكرر الانجراف الحقيقي المرصود
 * بين D1 المنشورة و`schema.sql` المصدر (الجدول الحي نُشئ قبل إضافة
 * هذا الافتراضي ولم يُرحَّل أبداً). النسخة في هذا المستودع تملك
 * الافتراضي أصلاً فلا تُكرر الخلل الحقيقي دون هذه الخطوة الصريحة —
 * الاختبار بدونها ينجح حتى بلا الإصلاح لأن قاعدة الاختبار ليست
 * منجرفة، وهذا يُخفي الحاجة الفعلية للإصلاح.
 */
const DRIFTED_COLUMNS = new Set(['last_modified', 'created_at_epoch', 'last_modified_epoch']);

async function simulateDriftedLastModifiedColumn(table: 'expenses' | 'salary_withdrawals'): Promise<void> {
  const columns = await env.DB.prepare(`PRAGMA table_info(${table})`).all<{
    name: string;
    type: string;
    notnull: number;
    pk: number;
    dflt_value: unknown;
  }>();
  const defs = columns.results.map((col) => {
    const notnull = col.notnull === 1 ? ' NOT NULL' : '';
    const pk = col.pk === 1 ? ' PRIMARY KEY AUTOINCREMENT' : '';
    // فقط الأعمدة الثلاثة المعنية تفقد افتراضيها — بقية الأعمدة
    // (employee_link_cleared، is_auto_generated، …) تبقى كما هي
    // تماماً حتى لا نُدخل انجرافاً غير واقعي لم يُرصد فعلياً.
    const hasDefault = !DRIFTED_COLUMNS.has(col.name) && col.dflt_value !== null;
    const dflt = hasDefault ? ` DEFAULT ${col.dflt_value}` : '';
    return `${col.name} ${col.type}${notnull}${dflt}${pk}`;
  });
  await env.DB.prepare(`DROP TABLE ${table}`).run();
  await env.DB.prepare(`CREATE TABLE ${table} (${defs.join(', ')})`).run();
  // PRAGMA table_info لا يُظهر قيود UNIQUE الجدولية — createRecord
  // يعتمد `ON CONFLICT(local_uuid)` فلا بد من استعادتها صراحة.
  await env.DB.prepare(`CREATE UNIQUE INDEX ${table}_local_uuid_uq ON ${table}(local_uuid)`).run();
}

describe('expenses/salary_withdrawals create without a last_modified key (real Android wire shape)', () => {
  it('creates both the expense and its linked salary_withdrawals mirror in one batch, exactly as the outbox drains them — even on a live D1 schema drifted before last_modified got a DEFAULT', async () => {
    await simulateDriftedLastModifiedColumn('expenses');
    await simulateDriftedLastModifiedColumn('salary_withdrawals');
    const expenseData: Record<string, unknown> = {
      local_uuid: EXPENSE_UUID,
      expense_type: 'سحب راتب',
      expense_kind: 'salary_withdrawal',
      // Android's ExpensesRepositoryImpl now defaults a blank description
      // to the expense type before this reaches the wire (separate root
      // fix, ExpensesRepositoryImpl.insert) — exercise that corrected
      // contract here rather than re-introduce the empty-description bug.
      description: 'سحب راتب',
      amount: 6000,
      date: '2027-01-01',
      hotel_day_key: '2027-01-01',
      employee_uuid: EMPLOYEE_UUID,
      is_auto_generated: 0,
      created_at: 1798849588,
      updated_at: 1798849588,
      version: 1,
      vector_clock: '{"cf_dev_1":2}',
      device_id: 'cf_dev_1',
      // ✅ deliberately no last_modified / created_at_epoch / last_modified_epoch —
      // exactly what PushWireContract actually sends today.
    };
    const withdrawalData: Record<string, unknown> = {
      local_uuid: WITHDRAWAL_UUID,
      // employee_id travels as the source device's own local numeric id —
      // structurally NOT NULL on the server but never resolved across
      // devices (employee_uuid is the real cross-device link; see the
      // orphan-guard comment in database.ts). Matches the real dead-letter
      // payload, which carried "employeeId":10 verbatim.
      employee_id: 10,
      employee_uuid: EMPLOYEE_UUID,
      withdraw_date: 1798801260000,
      withdrawal_type: 'سحب راتب',
      amount: 6000,
      hotel_day_key: '2027-01-01',
      expense_uuid: EXPENSE_UUID,
      reason: `expense_uuid:${EXPENSE_UUID}`,
      created_at: 1798849588,
      updated_at: 1798849588,
      version: 1,
      vector_clock: '{"cf_dev_1":1}',
      device_id: 'cf_dev_1',
    };
    expect('last_modified' in expenseData).toBe(false);
    expect('last_modified' in withdrawalData).toBe(false);

    // ExpensesRepositoryImpl.insert() enqueues "expenses" before the
    // salary_withdrawals mirror (saveMirror) — same order here so the
    // FK lookup on expense_uuid resolves within the batch.
    const res = await pushOperations(await adminAuthHeader(), [
      pushOp('expenses', 'create', expenseData),
      pushOp('salary_withdrawals', 'create', withdrawalData),
    ]);
    const body = (await res.json()) as { results: { status: string; success: boolean; error?: string }[] };

    expect(body.results[0].error).toBeUndefined();
    expect(body.results[0].success).toBe(true);
    expect(body.results[0].status).not.toBe('validation_error');
    expect(body.results[1].error).toBeUndefined();
    expect(body.results[1].success).toBe(true);
    expect(body.results[1].status).not.toBe('validation_error');

    const expenseRow = await env.DB
      .prepare('SELECT last_modified, created_at_epoch, last_modified_epoch FROM expenses WHERE local_uuid = ?')
      .bind(EXPENSE_UUID)
      .first<{ last_modified: number; created_at_epoch: number; last_modified_epoch: number }>();
    expect(expenseRow?.last_modified).toBeGreaterThan(0);
    expect(expenseRow?.created_at_epoch).toBe(0);
    expect(expenseRow?.last_modified_epoch).toBe(0);

    const withdrawalRow = await env.DB
      .prepare('SELECT last_modified FROM salary_withdrawals WHERE local_uuid = ?')
      .bind(WITHDRAWAL_UUID)
      .first<{ last_modified: number }>();
    expect(withdrawalRow?.last_modified).toBeGreaterThan(0);
  });
});
