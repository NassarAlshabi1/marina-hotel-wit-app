// ═══════════════════════════════════════════════════════════════════
//  Self-authored server change (تدقيق تقرير تعارضات 2027-01-01:
//  120 تعارضاً من جهاز واحد خلال 7 دقائق على حجز واحد).
//
//  الجهاز يعدّل الصف مرتين قبل اعتماد ردّ الدفعة الأولى (اعتماد الفائز
//  يؤجَّل عمداً عند وجود تعديل محلي أحدث). الخادم كان يرى «تغيّر الطرفان
//  منذ base» فيُبقي قيمته — أي تعديل الجهاز السابق — ويسقط الأحدث.
//  الآن: إذا كان كل تقدّم في ساعة الصف منذ base من عُقدة الجهاز نفسه،
//  فقيمته الجديدة تُطبَّق. تقدّم كاتب آخر يُبقي القرار القديم.
// ═══════════════════════════════════════════════════════════════════
import { describe, expect, it } from 'vitest';
import { planThreeWayMerge, serverChangeIsSelfAuthored } from '../src/database';

const BASE = { price: 20000, adjustment: 0, vector_clock: '{"d1_direct_upload":1}' };
const INCOMING = {
  price: 16000,
  adjustment: -4000,
  vector_clock: '{"d1_direct_upload":1,"dev_A":2}',
};

describe('self-authored server change in three-way merge', () => {
  it('a device revising its own not-yet-adopted write is applied, not dropped', () => {
    const existing = {
      price: 17000,
      adjustment: -3000,
      vector_clock: '{"d1_direct_upload":1,"dev_A":1}',
      device_id: 'dev_A',
    };
    expect(serverChangeIsSelfAuthored(existing, BASE, 'dev_A')).toBe(true);
    const plan = planThreeWayMerge(existing, INCOMING, BASE, undefined, 'dev_A');
    expect(plan.conflictFields).toEqual([]);
    expect(plan.appliedFields).toEqual(expect.arrayContaining(['price', 'adjustment']));
    expect(plan.data.price).toBe(16000);
    expect(plan.data.adjustment).toBe(-4000);
  });

  it('a real concurrent writer still wins (unchanged behaviour)', () => {
    const existing = {
      price: 19000,
      adjustment: -1000,
      vector_clock: '{"d1_direct_upload":1,"dev_B":1}',
      device_id: 'dev_B',
    };
    expect(serverChangeIsSelfAuthored(existing, BASE, 'dev_A')).toBe(false);
    const plan = planThreeWayMerge(existing, INCOMING, BASE, undefined, 'dev_A');
    expect(plan.conflictFields.sort()).toEqual(['adjustment', 'price']);
    expect(plan.data.price).toBeUndefined();
    expect(plan.data.adjustment).toBeUndefined();
  });

  it('a mixed advance (this device AND another) is a conflict', () => {
    const existing = {
      price: 17000,
      adjustment: -3000,
      vector_clock: '{"d1_direct_upload":1,"dev_A":1,"dev_B":1}',
    };
    expect(serverChangeIsSelfAuthored(existing, BASE, 'dev_A')).toBe(false);
    const plan = planThreeWayMerge(existing, INCOMING, BASE, undefined, 'dev_A');
    expect(plan.conflictFields.sort()).toEqual(['adjustment', 'price']);
  });

  it('without a deviceId the legacy verdict is kept', () => {
    const existing = { price: 17000, adjustment: -3000, vector_clock: '{"d1_direct_upload":1,"dev_A":1}' };
    expect(serverChangeIsSelfAuthored(existing, BASE, undefined)).toBe(false);
    const plan = planThreeWayMerge(existing, INCOMING, BASE);
    expect(plan.conflictFields.sort()).toEqual(['adjustment', 'price']);
  });

  it('unreadable server clock or no advance is not self-authored', () => {
    expect(serverChangeIsSelfAuthored({ vector_clock: 'not-json' }, BASE, 'dev_A')).toBe(false);
    expect(serverChangeIsSelfAuthored({ vector_clock: '{}' }, BASE, 'dev_A')).toBe(false);
    // clock identical to base → nothing advanced on the server
    expect(
      serverChangeIsSelfAuthored({ vector_clock: '{"d1_direct_upload":1}' }, BASE, 'dev_A')
    ).toBe(false);
  });

  it('computed booking totals follow the same rule', () => {
    const base = { total_due_cached: 706000, vector_clock: '{"dev_A":1}' };
    const existing = { total_due_cached: 683000, vector_clock: '{"dev_A":2}' };
    const incoming = { total_due_cached: 596000, vector_clock: '{"dev_A":3}' };
    const plan = planThreeWayMerge(existing, incoming, base, 'bookings', 'dev_A');
    expect(plan.conflictFields).toEqual([]);
    expect(plan.data.total_due_cached).toBe(596000);
    const other = planThreeWayMerge(
      { total_due_cached: 683000, vector_clock: '{"dev_B":1,"dev_A":1}' },
      incoming, base, 'bookings', 'dev_A'
    );
    expect(other.conflictFields).toEqual(['total_due_cached']);
    expect(other.data.total_due_cached).toBeUndefined();
  });
});
