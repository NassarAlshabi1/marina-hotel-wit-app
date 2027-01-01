// ═══════════════════════════════════════════════════════════════
//  sync.gaps0019.test.ts — إغلاق فجوات المزامنة (Worker/D1)
//  البنود: #1 مرآة المخزون، #6 custom_list_items، #8 قيود UUID
//  الطبيعية، #9 تصنيف القيود الفريدة، #10 مسح null المحمي،
//  #16 استثناء devices، #18 كشف الاستعادة غير المتسقة،
//  #21 ختم last_modified، #24 مرآة blacklist.
//  مبدأ المالك: لا اعتماد على id الرقمي في أي قرار عابر للأجهزة.
// ═══════════════════════════════════════════════════════════════

import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { classifyPushError } from '../src/database';
import {
  resetDb,
  adminAuthHeader,
  pull,
  pushOp,
  pushOperations,
  roomPayload,
  uniqueUuid,
  type PushResponseBody,
} from './helpers';

beforeEach(async () => {
  await resetDb();
});

async function push(auth: string, ops: unknown[]): Promise<PushResponseBody> {
  const res = await pushOperations(auth, ops);
  expect(res.status).toBe(200);
  return (await res.json()) as PushResponseBody;
}

async function rowOf(
  table: string,
  localUuid: string
): Promise<Record<string, unknown> | null> {
  return env.DB.prepare(`SELECT * FROM ${table} WHERE local_uuid = ?`)
    .bind(localUuid)
    .first<Record<string, unknown>>();
}

const base = {
  created_at: 1700000000,
  updated_at: 1700000000,
  last_modified: 1700000000,
  version: 1,
  origin: 'local',
  vector_clock: '{}',
  device_id: 'device-A',
};

async function seedBooking(uuid: string): Promise<void> {
  await env.DB.prepare(
    `INSERT INTO bookings (local_uuid, room_number, guest_name, guest_phone,
       guest_nationality, checkin_date, checkout_date, status,
       created_at, updated_at, last_modified, version, vector_clock, device_id)
     VALUES (?, '101', 'نزيل', '777', 'يمني', '2026-12-13', '2026-12-15',
       'محجوزة', 1700000000, 1700000000, 1700000000, 1, '{}', 'device-A')`
  )
    .bind(uuid)
    .run();
}

async function seedEmployee(uuid: string): Promise<void> {
  await env.DB.prepare(
    `INSERT INTO employees (local_uuid, name, basic_salary, status,
       created_at, updated_at, last_modified, version, vector_clock, device_id)
     VALUES (?, 'موظف', 50000, 'active',
       1700000000, 1700000000, 1700000000, 1, '{}', 'device-A')`
  )
    .bind(uuid)
    .run();
}

async function seedRoom(uuid: string, roomNumber = '101', price = 10000): Promise<void> {
  await env.DB.prepare(
    `INSERT INTO rooms (local_uuid, room_number, type, price, status,
       created_at, updated_at, last_modified, version, vector_clock, device_id)
     VALUES (?, ?, 'double', ?, 'available',
       1700000000, 1700000000, 1700000000, 1, '{}', 'device-A')`
  )
    .bind(uuid, roomNumber, price)
    .run();
}

describe('0019 #1 inventory mirrors', () => {
  it('current_quantity mirrors to quantity and back; transaction_type mirrors movement_type', async () => {
    const auth = await adminAuthHeader();
    const itemUuid = uniqueUuid('item');
    const created = await push(auth, [
      pushOp('inventory_items', 'create', {
        ...base,
        local_uuid: itemUuid,
        name: 'سكر',
        unit: 'كيس',
        current_quantity: 12.5,
        minimum_quantity: 2,
        is_active: 1,
        sync_timestamp: 1700000000,
      }),
    ]);
    expect(created.summary.success).toBe(1);
    let row = await rowOf('inventory_items', itemUuid);
    expect(row?.current_quantity).toBe(12.5);
    expect(row?.quantity).toBe(12.5); // legacy Flutter column kept in sync
    expect(row?.sync_timestamp).toBe(1700000000);

    // Legacy client writes quantity only — canonical follows.
    const updated = await push(auth, [
      pushOp(
        'inventory_items',
        'update',
        { ...base, local_uuid: itemUuid, name: 'سكر', quantity: 9 },
        { vectorClock: '{"device-A":2}' }
      ),
    ]);
    expect(updated.summary.success).toBe(1);
    row = await rowOf('inventory_items', itemUuid);
    expect(row?.current_quantity).toBe(9);
    expect(row?.quantity).toBe(9);
    // #21: last_modified stamped server-side on update
    expect(Number(row?.last_modified)).toBeGreaterThan(1700000000);

    const txUuid = uniqueUuid('invtx');
    const tx = await push(auth, [
      pushOp('inventory_transactions', 'create', {
        ...base,
        local_uuid: txUuid,
        item_id: 1,
        item_local_uuid: itemUuid,
        transaction_type: 'in',
        quantity: 5,
        balance_after: 14,
        transaction_time: 1700000000000,
        user_uuid: uniqueUuid('user'),
      }),
    ]);
    expect(tx.summary.success).toBe(1);
    const txRow = await rowOf('inventory_transactions', txUuid);
    expect(txRow?.transaction_type).toBe('in');
    expect(txRow?.movement_type).toBe('in');
    expect(txRow?.transaction_time).toBe(1700000000000);
  });
});

describe('0019 #6 custom_list_items', () => {
  it('creates, pulls as its own entity, and classifies list+name duplicate', async () => {
    const auth = await adminAuthHeader();
    const uuid = uniqueUuid('cli');
    const payload = {
      ...base,
      local_uuid: uuid,
      list_key: 'expense_type',
      name: 'وقود',
      sort_order: 3,
      is_active: 1,
      is_system: 0,
    };
    const created = await push(auth, [pushOp('custom_list_items', 'create', payload)]);
    expect(created.summary.success).toBe(1);

    const pulled = await pull(auth);
    const change = pulled.changes.find((c) => c.local_uuid === uuid);
    expect(change?._entity).toBe('custom_list_items');
    expect(change?.name).toBe('وقود');

    const dup = await push(auth, [
      pushOp('custom_list_items', 'create', { ...payload, local_uuid: uniqueUuid('cli') }),
    ]);
    expect(dup.summary.failed).toBe(1);
    expect(dup.results[0].status).toBe('duplicate');
  });
});

describe('0019 #8 UUID natural keys (no numeric-id constraints)', () => {
  it('booking_nights: numeric collision allowed, UUID duplicate classified', async () => {
    const auth = await adminAuthHeader();
    const night = (uuid: string, bookingLocalId: number, bookingUuid: string) =>
      pushOp('booking_nights', 'create', {
        ...base,
        local_uuid: uuid,
        booking_local_id: bookingLocalId,
        booking_uuid_cache: bookingUuid,
        hotel_day_key: '2026-12-13',
        night_start: '2026-12-13',
        night_end: '2026-12-14',
        nightly_rate: 10000,
        base_rate: 10000,
        final_rate: 10000,
      });
    // Same device-local numeric id + day, different bookings: allowed now.
    const bookingA = uniqueUuid('booking');
    const bookingB = uniqueUuid('booking');
    await seedBooking(bookingA);
    await seedBooking(bookingB);
    const both = await push(auth, [
      night(uniqueUuid('night'), 1, bookingA),
      night(uniqueUuid('night'), 1, bookingB),
    ]);
    expect(both.summary.success).toBe(2);

    const bookingUuid = uniqueUuid('booking');
    await seedBooking(bookingUuid);
    await push(auth, [night(uniqueUuid('night'), 7, bookingUuid)]);
    const dup = await push(auth, [night(uniqueUuid('night'), 9, bookingUuid)]);
    expect(dup.summary.failed).toBe(1);
    expect(dup.results[0].status).toBe('duplicate');
  });

  it('salary_cycles: employee_uuid + cycle_key is the unique key', async () => {
    const auth = await adminAuthHeader();
    const cycle = (uuid: string, employeeId: number, employeeUuid: string) =>
      pushOp('salary_cycles', 'create', {
        ...base,
        local_uuid: uuid,
        employee_id: employeeId,
        employee_uuid: employeeUuid,
        cycle_key: '2026-12',
        status: 'draft',
      });
    const empA = uniqueUuid('emp');
    const empB = uniqueUuid('emp');
    await seedEmployee(empA);
    await seedEmployee(empB);
    const both = await push(auth, [
      cycle(uniqueUuid('cycle'), 1, empA),
      cycle(uniqueUuid('cycle'), 1, empB),
    ]);
    expect(both.summary.success).toBe(2);

    const employeeUuid = uniqueUuid('emp');
    await seedEmployee(employeeUuid);
    await push(auth, [cycle(uniqueUuid('cycle'), 3, employeeUuid)]);
    const dup = await push(auth, [cycle(uniqueUuid('cycle'), 4, employeeUuid)]);
    expect(dup.summary.failed).toBe(1);
    expect(dup.results[0].status).toBe('duplicate');
  });
});

describe('0019 #9 unique-failure classification', () => {
  it('rooms.room_number collision is a conflict, not a bare failure', async () => {
    const auth = await adminAuthHeader();
    await push(auth, [pushOp('rooms', 'create', roomPayload({ room_number: '101' }))]);
    const dup = await push(auth, [
      pushOp('rooms', 'create', roomPayload({ room_number: '101' })),
    ]);
    expect(dup.summary.failed).toBe(1);
    expect(dup.results[0].status).toBe('conflict');
    expect(dup.results[0].constraint).toContain('room_number');
  });

  it('classifyPushError maps constraint families', () => {
    expect(
      classifyPushError('UNIQUE constraint failed: payment_voids.original_payment_uuid')
        ?.status
    ).toBe('duplicate');
    expect(
      classifyPushError('UNIQUE constraint failed: inventory_items.name')?.status
    ).toBe('conflict');
    expect(
      classifyPushError('NOT NULL constraint failed: rooms.type')?.status
    ).toBe('validation_error');
    expect(classifyPushError('database is locked')).toBeNull();
  });
});

describe('0019 #10 explicit null clearing with NOT NULL protection', () => {
  it('clears nullable columns and keeps NOT NULL values', async () => {
    const auth = await adminAuthHeader();
    const uuid = uniqueUuid('booking');
    await push(auth, [
      pushOp('bookings', 'create', {
        ...base,
        local_uuid: uuid,
        room_number: '101',
        guest_name: 'نزيل',
        guest_phone: '777',
        guest_nationality: 'يمني',
        checkin_date: '2026-12-13',
        checkout_date: '2026-12-15',
        status: 'محجوزة',
      }),
    ]);
    const updated = await push(auth, [
      pushOp(
        'bookings',
        'update',
        {
          ...base,
          local_uuid: uuid,
          checkout_date: null, // nullable → clears
          guest_name: null, // NOT NULL → protected, kept
        },
        { vectorClock: '{"device-A":2}' }
      ),
    ]);
    expect(updated.summary.success).toBe(1);
    const row = await rowOf('bookings', uuid);
    expect(row?.checkout_date).toBeNull();
    expect(row?.guest_name).toBe('نزيل');
  });
});

describe('0019 #16 devices identity + #21 delete stamp', () => {
  it('never stamps the pusher identity over a devices row', async () => {
    const auth = await adminAuthHeader();
    const uuid = uniqueUuid('device');
    await push(auth, [
      pushOp(
        'devices',
        'create',
        {
          ...base,
          local_uuid: uuid,
          device_id: 'device-B',
          device_name: 'هاتف الاستقبال',
          status: 'active',
        },
        { deviceId: 'device-A' }
      ),
    ]);
    let row = await rowOf('devices', uuid);
    expect(row?.device_id).toBe('device-B');

    // Update from another device without identity: identity kept.
    const { device_id: _omit, ...baseNoDevice } = base;
    await push(auth, [
      pushOp(
        'devices',
        'update',
        { ...baseNoDevice, local_uuid: uuid, device_name: 'اسم جديد' },
        { deviceId: 'device-A', vectorClock: '{"device-A":2}' }
      ),
    ]);
    row = await rowOf('devices', uuid);
    expect(row?.device_id).toBe('device-B');
    expect(row?.device_name).toBe('اسم جديد');

    await push(auth, [pushOp('devices', 'delete', { local_uuid: uuid }, { vectorClock: '{"device-A":99}', updatedAt: Math.floor(Date.now() / 1000) + 1000 })]);
    row = await rowOf('devices', uuid);
    expect(row?.deleted_at).not.toBeNull();
    expect(Number(row?.last_modified)).toBeGreaterThan(1700000000);
  });
});

describe('0019 #24 blacklist legacy mirror', () => {
  it('guest_* columns mirror the current fields on write', async () => {
    const auth = await adminAuthHeader();
    const uuid = uniqueUuid('bl');
    await push(auth, [
      pushOp('blacklist', 'create', {
        ...base,
        local_uuid: uuid,
        name: 'فلان الفلاني',
        nationality: 'يمني',
        national_id: '123456',
        phone: '777000111',
        reason: 'سبب',
        reported_by: 'police',
        active: 1,
        created_at_iso: '2026-12-13T10:00:00.000Z',
      }),
    ]);
    const row = await rowOf('blacklist', uuid);
    expect(row?.guest_name).toBe('فلان الفلاني');
    expect(row?.guest_phone).toBe('777000111');
    expect(row?.guest_id_number).toBe('123456');
    expect(row?.is_active).toBe(1);
    expect(row?.added_by).toBe('police');
    expect(row?.added_date).toBe('2026-12-13');
  });
});

describe('0019 #18 inconsistent-restore epoch guard', () => {
  it('rotates epoch when sync_clock is zeroed while data exists', async () => {
    const auth = await adminAuthHeader();
    await push(auth, [pushOp('rooms', 'create', roomPayload())]);
    const before = (await pull(auth)).epoch;
    expect(before).toBeTruthy();

    // Simulate a partial restore: data present, clock lost.
    await env.DB.prepare('UPDATE sync_clock SET last_ts = 0 WHERE id = 1').run();
    const after = (await pull(auth)).epoch;
    expect(after).toBeTruthy();
    expect(after).not.toBe(before);

    // Guard fires once: clock re-seeded, epoch stable afterwards.
    const clock = await env.DB.prepare('SELECT last_ts FROM sync_clock WHERE id = 1')
      .first<{ last_ts: number }>();
    expect(Number(clock?.last_ts)).toBeGreaterThan(0);
    expect((await pull(auth)).epoch).toBe(after);
  });
});

describe('0019 #20 dropped fields are reported, never silent', () => {
  it('unknown payload field surfaces in dropped_fields on create and update', async () => {
    const auth = await adminAuthHeader();
    const uuid = uniqueUuid('room');
    const created = await push(auth, [
      pushOp('rooms', 'create', {
        ...roomPayload({ room_number: '777' }),
        local_uuid: uuid,
        future_client_field: 'x',
      }),
    ]);
    expect(created.summary.success).toBe(1);
    expect(created.results[0].dropped_fields).toContain('future_client_field');

    const updated = await push(auth, [
      pushOp(
        'rooms',
        'update',
        { ...base, local_uuid: uuid, another_unknown: 1, type: null },
        { vectorClock: '{"device-A":2}' }
      ),
    ]);
    expect(updated.summary.success).toBe(1);
    // unknown column + NOT NULL null-clear both reported
    expect(updated.results[0].dropped_fields).toContain('another_unknown');
    expect(updated.results[0].dropped_fields).toContain('type');
  });
});

describe('0019 #22 withdraw_date + applied_at wire contracts', () => {
  it('legacy epoch-ms withdraw_date stores as yyyy-MM-dd (Asia/Aden)', async () => {
    const auth = await adminAuthHeader();
    const uuid = uniqueUuid('wd');
    const employeeUuid = uniqueUuid('emp');
    await seedEmployee(employeeUuid);
    // 2026-12-13T22:30:00Z = 2026-12-14 01:30 in Aden
    const ms = Date.parse('2026-12-13T22:30:00.000Z');
    const created = await push(auth, [
      pushOp('salary_withdrawals', 'create', {
        ...base,
        local_uuid: uuid,
        employee_id: 1,
        employee_uuid: employeeUuid,
        employee_name: 'موظف تجريبي',
        amount: 5000,
        withdraw_date: ms,
      }),
    ]);
    expect(created.summary.success).toBe(1);
    const row = await rowOf('salary_withdrawals', uuid);
    expect(row?.withdraw_date).toBe('2026-12-14');
    expect(row?.employee_name).toBe('موظف تجريبي'); // #20: no longer dropped

    const bad = await push(auth, [
      pushOp('salary_withdrawals', 'create', {
        ...base,
        local_uuid: uniqueUuid('wd'),
        employee_id: 1,
        amount: 1,
        withdraw_date: 'not-a-date',
      }),
    ]);
    expect(bad.summary.failed).toBe(1);
    expect(bad.results[0].status).toBe('validation_error');
    expect(bad.results[0].error).toContain('withdraw_date');
  });

  it('applied_at milliseconds normalize to seconds; defaults fill (#23)', async () => {
    const auth = await adminAuthHeader();
    const uuid = uniqueUuid('bpa');
    const bookingUuid = uniqueUuid('booking');
    await seedBooking(bookingUuid);
    await seedRoom(uniqueUuid('room'));
    const created = await push(auth, [
      pushOp('booking_price_adjustments', 'create', {
        ...base,
        local_uuid: uuid,
        booking_local_uuid: bookingUuid,
        booking_uuid: bookingUuid,
        room_number: '101',
        adjustment_type: null,
        adjustment_mode: null,
        amount: 1000,
        reason: 'خصم',
        effective_hotel_day: '2027-06-01',
        applied_at: 1700000000000,
      }),
    ]);
    expect(created.summary.success).toBe(1);
    const row = await rowOf('booking_price_adjustments', uuid);
    expect(row?.applied_at).toBe(1700000000);
    expect(row?.adjustment_type).toBe(0);
    expect(row?.adjustment_mode).toBe('per_night');
  });
});

describe('0019 #23/#24 employees defaults + employee_i_d mirror', () => {
  it('position null lands on موظف; employee_i_d mirrors employee_id', async () => {
    const auth = await adminAuthHeader();
    const uuid = uniqueUuid('emp');
    const created = await push(auth, [
      pushOp('employees', 'create', {
        ...base,
        local_uuid: uuid,
        name: 'موظف',
        basic_salary: 100000,
        position: null,
        status: 'نشط',
        employee_id: 'E-42',
      }),
    ]);
    expect(created.summary.success).toBe(1);
    let row = await rowOf('employees', uuid);
    expect(row?.position).toBe('موظف');
    expect(row?.employee_i_d).toBe('E-42');

    await push(auth, [
      pushOp(
        'employees',
        'update',
        { ...base, local_uuid: uuid, employee_id: 'E-43' },
        { vectorClock: '{"device-A":2}' }
      ),
    ]);
    row = await rowOf('employees', uuid);
    expect(row?.employee_i_d).toBe('E-43');
  });

  it('price_adjustments hotel_day_key null lands on empty default', async () => {
    const auth = await adminAuthHeader();
    const uuid = uniqueUuid('pa');
    const roomUuid = uniqueUuid('room');
    await seedRoom(roomUuid, '102', 40000);
    const created = await push(auth, [
      pushOp('price_adjustments', 'create', {
        ...base,
        local_uuid: uuid,
        target_type: 'room',
        target_uuid: roomUuid,
        adjustment_type: 'price_change',
        previous_value: 40000,
        new_value: 50000,
        reason: 'تحديث سعر',
        effective_date: '2027-06-01',
        applied_by: 'admin',
        hotel_day_key: null,
        adjustment_mode: null,
        applied_at: 1700000000000,
      }),
    ]);
    expect(created.summary.success).toBe(1);
    const row = await rowOf('price_adjustments', uuid);
    expect(row?.hotel_day_key).toBe('2027-06-01');
    expect(row?.adjustment_mode).toBe('per_night');
    expect(row?.applied_at).toBe(1700000000);
  });
});

describe('0019 #10 insert explicit null fails atomically as validation_error', () => {
  it('payment amount=null is not turned into a zero payment', async () => {
    const auth = await adminAuthHeader();
    const uuid = uniqueUuid('pay');
    const created = await push(auth, [
      pushOp('payments', 'create', {
        ...base,
        local_uuid: uuid,
        room_number: '101',
        amount: null,
        payment_date: '2026-12-13',
      }),
    ]);
    expect(created.summary.failed).toBe(1);
    expect(created.results[0].status).toBe('validation_error');
    expect(created.results[0].error).toContain('amount');
    expect(await rowOf('payments', uuid)).toBeNull();
  });
});
