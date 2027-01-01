// ═══════════════════════════════════════════════════════════════
//  sync.push.three-way-merge.test.ts — الدمج الثلاثي لكل حقل جوهري
//  (2026-12-16، أمر المالك «نفّذ الدمج الثلاثي للحقول الجوهرية»)
//
//  العميل يرسل base (القيم قبل تعديله) مع data (بعده):
//   • غيّره الجهاز فقط → يُطبَّق ولو خسر طابعه LWW.
//   • غيّره الخادم فقط → يبقى الخادمي (لا طمس بلقطة قديمة).
//   • غيّره الطرفان مختلفاً → تعارض حقيقي: يبقى الخادمي، يُسجَّل
//     three_way_merge، ويُرجَع في merge_conflicts.
//   • بلا base (Dart/قدامى) → LWW الحالي كما هو.
// ═══════════════════════════════════════════════════════════════

import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import {
  adminAuthHeader,
  pushOp,
  pushOperations,
  roomPayload,
  resetDb,
  uniqueUuid,
  type PushResponseBody,
} from './helpers';

beforeEach(async () => {
  await resetDb();
});

async function serverRow(localUuid: string): Promise<Record<string, unknown>> {
  const row = await env.DB.prepare('SELECT * FROM rooms WHERE local_uuid = ?')
    .bind(localUuid)
    .first<Record<string, unknown>>();
  expect(row).not.toBeNull();
  return row!;
}

async function conflictRows(localUuid: string) {
  const rows = await env.DB.prepare(
    'SELECT resolution FROM sync_conflicts WHERE entity_id = ?'
  )
    .bind(localUuid)
    .all<{ resolution: string }>();
  return rows.results;
}

async function createRoom(auth: string, overrides: Record<string, unknown> = {}) {
  const payload = roomPayload(overrides);
  const res = await pushOperations(auth, [pushOp('rooms', 'create', payload)]);
  const body = (await res.json()) as PushResponseBody;
  expect(body.summary.success).toBe(1);
  return payload;
}

/** تعديل خادمي من جهاز آخر (بلا base — مسار LWW) بطابع لاحق. */
async function serverEdit(
  auth: string,
  payload: Record<string, unknown>,
  changes: Record<string, unknown>
) {
  const server = await serverRow(payload.local_uuid as string);
  const res = await pushOperations(auth, [
    pushOp('rooms', 'update', { ...payload, ...changes }, {
      // ساعة مهيمنة على ساعة الإنشاء {device-A:1} — تعديل متسلسل نظيف
      // بلا تعارض LWW مسجل يلوّث تأكيدات الدمج.
      vectorClock: '{"device-A":1,"device-B":1}',
      updatedAt: (server.updated_at as number) + 100,
      deviceId: 'device-B',
    }),
  ]);
  const body = (await res.json()) as PushResponseBody;
  expect(body.summary.success).toBe(1);
  return serverRow(payload.local_uuid as string);
}

describe('three-way merge: disjoint field edits', () => {
  it('device-only field applies even when its timestamp would lose LWW; server-only field is not trampled by the stale snapshot', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100, status: 'available' });
    // جهاز آخر غيّر الحالة خادمياً بعد أن أخذ جهازنا لقطته.
    await serverEdit(auth, p, { status: 'occupied' });
    const before = await serverRow(p.local_uuid as string);

    // جهازنا غيّر السعر فقط، لكن لقطته تحمل الحالة القديمة وطابعه
    // أقدم من الخادم — بـLWW كان سيُرفض جملةً أو يطمس الحالة.
    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p, price: 250 }, {
        vectorClock: '{"device-A":1}',
        updatedAt: (before.updated_at as number) - 1000,
        base: { ...p },
      }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].merge_conflicts).toBeUndefined();

    const row = await serverRow(p.local_uuid as string);
    expect(row.price).toBe(250); // تعديل الجهاز طُبّق
    expect(row.status).toBe('occupied'); // تعديل الخادم لم يُطمس
    expect(await conflictRows(p.local_uuid as string)).toHaveLength(0);
  });

  it('both sides changed a field to the same value → no conflict', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100 });
    await serverEdit(auth, p, { price: 300 });

    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p, price: 300, type: 'suite' }, {
        base: { ...p },
      }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].merge_conflicts).toBeUndefined();
    const row = await serverRow(p.local_uuid as string);
    expect(row.price).toBe(300);
    expect(row.type).toBe('suite');
    expect(await conflictRows(p.local_uuid as string)).toHaveLength(0);
  });
});

describe('three-way merge: real same-field conflict', () => {
  it('keeps the server value, applies disjoint fields, records and returns the conflict', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100, type: 'double' });
    await serverEdit(auth, p, { price: 200 });

    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p, price: 300, type: 'suite' }, {
        base: { ...p },
      }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].merge_conflicts).toEqual(['price']);

    const row = await serverRow(p.local_uuid as string);
    expect(row.price).toBe(200); // الخادمي بقي — لا طمس صامت
    expect(row.type).toBe('suite'); // المنفصل طُبّق

    const conflicts = await conflictRows(p.local_uuid as string);
    expect(conflicts).toHaveLength(1);
    expect(conflicts[0].resolution).toBe('three_way_merge');
  });

  it('explicit null clear colliding with a server change conflicts instead of clearing', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { image_url: 'old.png' });
    await serverEdit(auth, p, { image_url: 'new.png' });

    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p, image_url: null }, { base: { ...p } }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.results[0].merge_conflicts).toEqual(['image_url']);
    const row = await serverRow(p.local_uuid as string);
    expect(row.image_url).toBe('new.png');
  });

  it('explicit null clear applies when the server did not touch the field', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { image_url: 'old.png' });
    await serverEdit(auth, p, { status: 'occupied' });

    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p, image_url: null }, { base: { ...p } }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.results[0].merge_conflicts).toBeUndefined();
    const row = await serverRow(p.local_uuid as string);
    expect(row.image_url).toBeNull();
    expect(row.status).toBe('occupied');
  });
});

describe('three-way merge: no device change / backward compatibility', () => {
  it('device changed nothing substantive → merged noop, version untouched', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100, status: 'available' });
    const afterServer = await serverEdit(auth, p, { status: 'occupied' });

    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p }, { base: { ...p } }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].status).toBe('merged');

    const row = await serverRow(p.local_uuid as string);
    expect(row.status).toBe('occupied');
    expect(row.version).toBe(afterServer.version);
    expect(row.updated_at).toBe(afterServer.updated_at);
    expect(await conflictRows(p.local_uuid as string)).toHaveLength(0);
  });

  it('without base the LWW contract is unchanged (older concurrent edit rejected)', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100, vector_clock: '{"device-A":3}' });
    const server = await serverRow(p.local_uuid as string);

    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p, price: 999 }, {
        vectorClock: '{"device-B":2}',
        updatedAt: (server.updated_at as number) - 1000,
        deviceId: 'device-B',
      }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1); // نجاح شكلي — الخادم فاز
    const row = await serverRow(p.local_uuid as string);
    expect(row.price).toBe(100);
  });

  it('explicit base:null and deviceId:null mean absent (Kotlin serializeNulls), create applies', async () => {
    const auth = await adminAuthHeader();
    const p = roomPayload({ price: 12250 });
    const res = await pushOperations(auth, [
      pushOp('rooms', 'create', p, { base: null, deviceId: null }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    const row = await serverRow(p.local_uuid as string);
    expect(row.price).toBe(12250);
  });

  it('array base is a validation_error, never silently merged', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100 });
    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p, price: 250 }, { base: [1, 2] }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.results[0].success).toBe(false);
    expect(body.results[0].status).toBe('validation_error');
    expect(body.results[0].error).toContain('base must be an object');
  });

  it('malformed base is a validation_error, never silently merged', async () => {
    const auth = await adminAuthHeader();
    const p = await createRoom(auth, { price: 100 });
    const res = await pushOperations(auth, [
      pushOp('rooms', 'update', { ...p, price: 250 }, { base: 'not-an-object' }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.results[0].success).toBe(false);
    expect(body.results[0].status).toBe('validation_error');
    const row = await serverRow(p.local_uuid as string);
    expect(row.price).toBe(100);
  });
});

// ─── الحقول المحسوبة (كاش الحجز) + علم __upload_booking_totals ──
//
// المحسوبة خارج حسم الحقول الجوهرية، لكن اختلافها عن المخزّن كتابة
// مقصودة: محسوبة-فقط مع base يجب أن تكتب الكاش فعلياً لا أن تُبتلع
// merged بلا كتابة. والعلم توجيه رفع محلي على صف الليلة: لا عمود
// ولا dropped_fields ولا تعارض دمج.

const syncStamps = {
  created_at: 1700000000,
  updated_at: 1700000000,
  last_modified: 1700000000,
  created_at_epoch: 0,
  last_modified_epoch: 0,
  version: 1,
  origin: 'local',
  vector_clock: '{}',
  device_id: 'device-A',
};

function bookingPayload(
  overrides: Record<string, unknown> = {}
): Record<string, unknown> {
  return {
    local_uuid: uniqueUuid('booking'),
    room_number: '103',
    guest_name: 'نزيل أصلي',
    guest_phone: '777',
    guest_nationality: 'يمني',
    checkin_date: '2026-12-13',
    checkout_date: '2026-12-15',
    status: 'محجوزة',
    notes: 'أصلية',
    discount: 0,
    expected_nights: 2,
    calculated_nights: 2,
    total_nights_cached: 2,
    total_due_cached: 100000,
    total_paid_cached: 40000,
    remaining_balance_cached: 60000,
    is_fully_paid: 0,
    is_overdue: 0,
    needs_checkout_review: 0,
    ...syncStamps,
    ...overrides,
  };
}

async function rowOf(
  table: string,
  localUuid: string
): Promise<Record<string, unknown>> {
  const row = await env.DB.prepare(
    `SELECT * FROM ${table} WHERE local_uuid = ?`
  )
    .bind(localUuid)
    .first<Record<string, unknown>>();
  expect(row).not.toBeNull();
  return row!;
}

async function createBooking(
  auth: string,
  overrides: Record<string, unknown> = {}
) {
  const payload = bookingPayload(overrides);
  const res = await pushOperations(auth, [
    pushOp('bookings', 'create', payload),
  ]);
  const body = (await res.json()) as PushResponseBody;
  expect(body.summary.success).toBe(1);
  return payload;
}

describe('three-way merge: computed booking cache', () => {
  it('computed-only update with base writes the cache instead of merged noop; replay is idempotent', async () => {
    const auth = await adminAuthHeader();
    const p = await createBooking(auth);
    const before = await rowOf('bookings', p.local_uuid as string);
    expect(before.total_due_cached).toBe(100000);

    // لا حقل جوهرياً تغيّر عن base — الإجماليات المحسوبة وحدها.
    const op = pushOp(
      'bookings',
      'update',
      {
        ...p,
        total_due_cached: 120000,
        total_paid_cached: 120000,
        remaining_balance_cached: 0,
        is_fully_paid: 1,
      },
      { base: { ...p } }
    );
    const res = await pushOperations(auth, [op]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].status).not.toBe('merged');
    expect(body.results[0].merge_conflicts).toBeUndefined();
    expect(body.results[0].dropped_fields).toBeUndefined();

    const row = await rowOf('bookings', p.local_uuid as string);
    expect(row.total_due_cached).toBe(120000);
    expect(row.total_paid_cached).toBe(120000);
    expect(row.remaining_balance_cached).toBe(0);
    expect(row.is_fully_paid).toBe(1);
    expect(row.guest_name).toBe('نزيل أصلي');
    expect(row.version as number).toBeGreaterThan(before.version as number);

    // إعادة إرسال العملية نفسها بمفتاحها: لا كتابة ثانية.
    const replay = await pushOperations(auth, [op]);
    const replayBody = (await replay.json()) as PushResponseBody;
    expect(replayBody.summary.success).toBe(1);
    const afterReplay = await rowOf('bookings', p.local_uuid as string);
    expect(afterReplay.version).toBe(row.version);
    expect(afterReplay.total_due_cached).toBe(120000);
  });

  it('exact match (substantive + computed identical to stored) stays merged noop', async () => {
    const auth = await adminAuthHeader();
    const p = await createBooking(auth);
    const before = await rowOf('bookings', p.local_uuid as string);

    const res = await pushOperations(auth, [
      pushOp('bookings', 'update', { ...p }, { base: { ...p } }),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].status).toBe('merged');

    const row = await rowOf('bookings', p.local_uuid as string);
    expect(row.version).toBe(before.version);
    expect(row.updated_at).toBe(before.updated_at);
    expect(row.total_due_cached).toBe(100000);
    expect(await conflictRows(p.local_uuid as string)).toHaveLength(0);
  });

  it('substantive + computed apply together; server-only substantive field is kept', async () => {
    const auth = await adminAuthHeader();
    const p = await createBooking(auth);
    // جهاز آخر غيّر الملاحظات خادمياً بعد لقطة جهازنا (بلا base).
    const seeded = await rowOf('bookings', p.local_uuid as string);
    const serverRes = await pushOperations(auth, [
      pushOp(
        'bookings',
        'update',
        { ...p, notes: 'خادمية' },
        {
          vectorClock: '{"device-A":1,"device-B":1}',
          updatedAt: (seeded.updated_at as number) + 100,
          deviceId: 'device-B',
        }
      ),
    ]);
    expect(((await serverRes.json()) as PushResponseBody).summary.success).toBe(1);

    const res = await pushOperations(auth, [
      pushOp(
        'bookings',
        'update',
        {
          ...p,
          guest_name: 'نزيل معدّل',
          total_due_cached: 90000,
          remaining_balance_cached: 50000,
        },
        { base: { ...p } }
      ),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].merge_conflicts).toBeUndefined();

    const row = await rowOf('bookings', p.local_uuid as string);
    expect(row.guest_name).toBe('نزيل معدّل'); // الجوهري طُبّق
    expect(row.total_due_cached).toBe(90000); // المحسوب كُتب
    expect(row.remaining_balance_cached).toBe(50000);
    expect(row.notes).toBe('خادمية'); // الخادمي وحده لم يُطمس
    expect(await conflictRows(p.local_uuid as string)).toHaveLength(0);
  });

  it('stale device computed cache does not overwrite a newer correct cache', async () => {
    const auth = await adminAuthHeader();
    const p = await createBooking(auth);
    const seeded = await rowOf('bookings', p.local_uuid as string);
    // جهاز أحدث كتب كاشاً صحيحاً بعد لقطة الجهاز القديم.
    const serverRes = await pushOperations(auth, [
      pushOp(
        'bookings',
        'update',
        { ...p, total_due_cached: 120000, total_paid_cached: 120000, remaining_balance_cached: 0, is_fully_paid: 1 },
        {
          vectorClock: '{"device-A":1,"device-B":1}',
          updatedAt: (seeded.updated_at as number) + 100,
          deviceId: 'device-B',
        }
      ),
    ]);
    expect(((await serverRes.json()) as PushResponseBody).summary.success).toBe(1);

    // جهاز قديم: محسوبة مختلفة عن base لكنها أقدم من كاش الخادم.
    const staleRes = await pushOperations(auth, [
      pushOp(
        'bookings',
        'update',
        { ...p, total_due_cached: 90000, remaining_balance_cached: 50000 },
        { base: { ...p } }
      ),
    ]);
    const staleBody = (await staleRes.json()) as PushResponseBody;
    expect(staleBody.summary.success).toBe(1);
    expect(staleBody.results[0].merge_conflicts).toContain('total_due_cached');
    let row = await rowOf('bookings', p.local_uuid as string);
    expect(row.total_due_cached).toBe(120000);
    expect(row.total_paid_cached).toBe(120000);
    expect(row.remaining_balance_cached).toBe(0);

    // وجهاز لم يغيّر المحسوبة عن base أصلاً: تعديله الجوهري يمر
    // ولقطته القديمة لا تطمس الكاش الأحدث، بلا تعارض.
    const unchangedRes = await pushOperations(auth, [
      pushOp(
        'bookings',
        'update',
        { ...p, guest_name: 'نزيل معدّل' },
        { base: { ...p } }
      ),
    ]);
    const unchangedBody = (await unchangedRes.json()) as PushResponseBody;
    expect(unchangedBody.summary.success).toBe(1);
    expect(unchangedBody.results[0].merge_conflicts).toBeUndefined();
    row = await rowOf('bookings', p.local_uuid as string);
    expect(row.guest_name).toBe('نزيل معدّل');
    expect(row.total_due_cached).toBe(120000);
    expect(row.remaining_balance_cached).toBe(0);
  });

  it('without base the LWW path still writes computed cache (and swallows the totals flag)', async () => {
    const auth = await adminAuthHeader();
    const p = await createBooking(auth);
    const before = await rowOf('bookings', p.local_uuid as string);

    const res = await pushOperations(auth, [
      pushOp(
        'bookings',
        'update',
        {
          ...p,
          total_paid_cached: 100000,
          remaining_balance_cached: 0,
          is_fully_paid: 1,
          __upload_booking_totals: 1,
        },
        {
          vectorClock: '{"device-A":2}',
          updatedAt: (before.updated_at as number) + 100,
        }
      ),
    ]);
    const body = (await res.json()) as PushResponseBody;
    expect(body.summary.success).toBe(1);
    expect(body.results[0].status).not.toBe('merged');
    expect(body.results[0].status).not.toBe('superseded');
    expect(body.results[0].dropped_fields).toBeUndefined();

    const row = await rowOf('bookings', p.local_uuid as string);
    expect(row.total_paid_cached).toBe(100000);
    expect(row.remaining_balance_cached).toBe(0);
    expect(row.is_fully_paid).toBe(1);
  });
});

describe('__upload_booking_totals wire flag on a night', () => {
  it('create and merge-update carrying the flag report no dropped_fields and no conflict', async () => {
    const auth = await adminAuthHeader();
    const bookingUuid = uniqueUuid('booking');
    await createBooking(auth, { local_uuid: bookingUuid });
    const night: Record<string, unknown> = {
      local_uuid: uniqueUuid('night'),
      booking_local_id: 1,
      booking_uuid_cache: bookingUuid,
      hotel_day_key: '2026-12-13',
      night_start: '2026-12-13',
      night_end: '2026-12-13',
      nightly_rate: 50000,
      base_rate: 50000,
      adjustment: 0,
      final_rate: 50000,
      sequence: 0,
      ...syncStamps,
    };

    const createRes = await pushOperations(auth, [
      pushOp('booking_nights', 'create', {
        ...night,
        __upload_booking_totals: 1,
      }),
    ]);
    const createBody = (await createRes.json()) as PushResponseBody;
    expect(createBody.summary.success).toBe(1);
    expect(createBody.results[0].dropped_fields).toBeUndefined();
    const created = await rowOf('booking_nights', night.local_uuid as string);
    expect(created.nightly_rate).toBe(50000);
    expect('__upload_booking_totals' in created).toBe(false);

    // تحديث بدمج ثلاثي يحمل العلم: يُنزع من الحمولة المطبقة، فلا
    // dropped ولا merge_conflicts، والتعديل الجوهري يمر.
    const updateRes = await pushOperations(auth, [
      pushOp(
        'booking_nights',
        'update',
        { ...night, nightly_rate: 45000, final_rate: 45000, __upload_booking_totals: 1 },
        { base: { ...night } }
      ),
    ]);
    const updateBody = (await updateRes.json()) as PushResponseBody;
    expect(updateBody.summary.success).toBe(1);
    expect(updateBody.results[0].dropped_fields).toBeUndefined();
    expect(updateBody.results[0].merge_conflicts).toBeUndefined();
    const row = await rowOf('booking_nights', night.local_uuid as string);
    expect(row.nightly_rate).toBe(45000);
    expect(row.final_rate).toBe(45000);
    expect(await conflictRows(night.local_uuid as string)).toHaveLength(0);
  });
});
