import { describe, expect, it } from 'vitest';
import { actorGatesForOperation } from '../src/actor-access';

/**
 * مراجعة 2027-01-02 لمسار المزامنة:
 *  • إحياء صف محذوف (tombstone) بحمولة لا تغيّر حقلاً كان يمرّ بلا بوابة —
 *    فيستطيع staff إعادة دفعة محذوفة إلى الإيرادات.
 */
type Op = Parameters<typeof actorGatesForOperation>[0];
const paymentOp = (data: Record<string, unknown>, existing: unknown, operation = 'create'): Op =>
  ({ entity: 'payments', operation, data, actor: null, vectorClock: '{}', updatedAt: 1, idempotencyKey: 'k', existing }) as unknown as Op;

describe('tombstone revival is gated as a create', () => {
  it('bare create on a deleted payment row requires payments.create', () => {
    const gates = actorGatesForOperation(paymentOp({ local_uuid: 'p1' }, { local_uuid: 'p1', deleted_at: 1700000000 }));
    expect(gates).toContain('payments.create');
  });

  it('a live row with no substantive change carries no gate (re-sync of a snapshot)', () => {
    expect(actorGatesForOperation(paymentOp({ local_uuid: 'p1' }, { local_uuid: 'p1', deleted_at: null }))).toEqual([]);
  });

  it('a delete of an already deleted row is not a revival', () => {
    expect(actorGatesForOperation(paymentOp({ local_uuid: 'p1' }, { local_uuid: 'p1', deleted_at: 1700000000 }, 'delete'))).not.toContain('payments.create');
  });
});
