// ═══════════════════════════════════════════════════════════════
//  sync.replace-children.test.ts — REPLACE must never delete
//  booking children server-side (feed finding, 2026-12-24)
//
//  SQLite/D1 INSERT OR REPLACE deletes the conflicting row and
//  reinserts it; with ON DELETE CASCADE children that would wipe
//  booking_nights/payments on a booking update. Inventory found:
//    * no server write uses REPLACE (booking update is
//      UPDATE … WHERE local_uuid; creates are plain/guarded INSERT
//      or ON CONFLICT(<explicit arbiter>) DO UPDATE/NOTHING);
//    * raw migrate INSERT OR REPLACE is rejected (400) since
//      2026-12-19 (isAllowedMigrateStatement);
//    * schema.sql/migrations define NO foreign keys at all, so no
//      CASCADE exists in D1 today — asserted below so adding one
//      later forces revisiting this contract.
//  These tests prove the behaviour end to end, and that a unique
//  collision on a non-UUID key is explicit (never a silent merge
//  of two distinct records). Sync identity is local_uuid only.
// ═══════════════════════════════════════════════════════════════

import { env, SELF } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { Database } from '../src/database';
import {
  resetDb,
  adminAuthHeader,
  paymentPayload,
  pushOp,
  pushOperations,
  roomPayload,
  uniqueUuid,
  type PushResponseBody,
} from './helpers';

beforeEach(async () => {
  await resetDb();
});

const base = {
  created_at: 1700000000,
  updated_at: 1700000000,
  last_modified: 1700000000,
  version: 1,
  origin: 'local',
  vector_clock: '{}',
  device_id: 'device-A',
};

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

/** Booking + 2 nights + 2 payments, all linked by booking UUID. */
async function seedBookingWithChildren(auth: string) {
  const bookingUuid = uniqueUuid('booking');
  const nightUuids = [uniqueUuid('night'), uniqueUuid('night')];
  const paymentUuids = [uniqueUuid('pay'), uniqueUuid('pay')];
  const days = ['2026-12-13', '2026-12-14'];
  const created = await push(auth, [
    pushOp('bookings', 'create', {
      ...base,
      local_uuid: bookingUuid,
      room_number: '103',
      guest_name: 'نزيل أصلي',
      guest_phone: '777',
      guest_nationality: 'يمني',
      checkin_date: '2026-12-13',
      checkout_date: '2026-12-15',
      status: 'محجوزة',
    }),
    ...nightUuids.map((uuid, i) =>
      pushOp('booking_nights', 'create', {
        ...base,
        local_uuid: uuid,
        booking_local_id: 1,
        booking_uuid_cache: bookingUuid,
        hotel_day_key: days[i],
        night_start: days[i],
        night_end: days[i],
        nightly_rate: 50000,
        final_rate: 50000,
      })
    ),
    ...paymentUuids.map((uuid, i) =>
      pushOp(
        'payments',
        'create',
        paymentPayload({
          local_uuid: uuid,
          amount: 50000 * (i + 1),
          booking_uuid_cache: bookingUuid,
          room_number: '103',
          hotel_day_key: days[i],
        })
      )
    ),
  ]);
  expect(created.summary.success).toBe(5);
  expect(created.summary.failed).toBe(0);
  return { bookingUuid, nightUuids, paymentUuids, days };
}

async function childrenSnapshot(bookingUuid: string) {
  const nights = await env.DB.prepare(
    'SELECT id, local_uuid, booking_uuid_cache, hotel_day_key, final_rate ' +
      'FROM booking_nights WHERE booking_uuid_cache = ? ORDER BY hotel_day_key'
  )
    .bind(bookingUuid)
    .all<Record<string, unknown>>();
  const payments = await env.DB.prepare(
    'SELECT id, local_uuid, booking_uuid_cache, hotel_day_key, amount ' +
      'FROM payments WHERE booking_uuid_cache = ? ORDER BY amount'
  )
    .bind(bookingUuid)
    .all<Record<string, unknown>>();
  return { nights: nights.results, payments: payments.results };
}

describe('REPLACE / booking children (server-side)', () => {
  it('booking update preserves nights + payments and the booking row id', async () => {
    const auth = await adminAuthHeader();
    const { bookingUuid } = await seedBookingWithChildren(auth);
    const before = await rowOf('bookings', bookingUuid);
    const childrenBefore = await childrenSnapshot(bookingUuid);
    expect(childrenBefore.nights).toHaveLength(2);
    expect(childrenBefore.payments).toHaveLength(2);

    const updated = await push(auth, [
      pushOp(
        'bookings',
        'update',
        {
          ...base,
          local_uuid: bookingUuid,
          guest_name: 'نزيل معدّل',
          notes: 'تحديث لا يمس الأطفال',
        },
        { vectorClock: '{"device-A":2}' }
      ),
    ]);
    expect(updated.summary.success).toBe(1);
    expect(updated.summary.failed).toBe(0);

    const after = await rowOf('bookings', bookingUuid);
    expect(after?.guest_name).toBe('نزيل معدّل');
    // Same physical row: an in-place UPDATE, not delete+reinsert
    // (REPLACE would allocate a new AUTOINCREMENT id and, with FK
    // CASCADE, delete the children in between).
    expect(after?.id).toBe(before?.id);
    // Children byte-identical: same ids, UUID links, days, amounts.
    expect(await childrenSnapshot(bookingUuid)).toEqual(childrenBefore);
  });

  it('raw migrate INSERT OR REPLACE into bookings is rejected; booking + children intact', async () => {
    const auth = await adminAuthHeader();
    const { bookingUuid } = await seedBookingWithChildren(auth);
    const childrenBefore = await childrenSnapshot(bookingUuid);

    const res = await SELF.fetch('https://example.com/api/sync/migrate', {
      method: 'POST',
      headers: { Authorization: auth, 'Content-Type': 'application/sql' },
      body:
        'INSERT OR REPLACE INTO bookings (local_uuid, room_number, guest_name, ' +
        'guest_phone, guest_nationality, checkin_date, status, created_at, ' +
        `updated_at, last_modified, version) VALUES ('${bookingUuid}', '999', ` +
        `'مستبدل', '000', 'يمني', '2026-12-13', 'محجوزة', 1700000000, ` +
        '1700000000, 1700000000, 99);',
    });
    expect(res.status).toBe(400);
    const body = (await res.json()) as { error?: string };
    expect(body.error).toContain('OR REPLACE is rejected');

    const booking = await rowOf('bookings', bookingUuid);
    expect(booking?.guest_name).toBe('نزيل أصلي');
    expect(booking?.room_number).toBe('103');
    expect(await childrenSnapshot(bookingUuid)).toEqual(childrenBefore);
  });

  it('schema defines no FK / ON DELETE CASCADE on booking children', async () => {
    const rows = await env.DB.prepare(
      "SELECT name, sql FROM sqlite_master WHERE type = 'table' " +
        "AND name IN ('bookings', 'booking_nights', 'payments')"
    ).all<{ name: string; sql: string }>();
    expect(rows.results.map((r) => r.name).sort()).toEqual([
      'booking_nights',
      'bookings',
      'payments',
    ]);
    for (const row of rows.results) {
      expect(row.sql.toUpperCase()).not.toContain('REFERENCES');
      expect(row.sql.toUpperCase()).not.toContain('ON DELETE');
      expect(row.sql.toUpperCase()).not.toContain('CASCADE');
    }
  });
});

describe('unique conflicts are explicit (UUID arbiter only)', () => {
  it('booking_nights natural-key collision (different UUID) fails as duplicate, original preserved', async () => {
    const auth = await adminAuthHeader();
    const { bookingUuid, nightUuids, days } = await seedBookingWithChildren(auth);

    const dupUuid = uniqueUuid('night');
    const dup = await push(auth, [
      pushOp('booking_nights', 'create', {
        ...base,
        local_uuid: dupUuid,
        booking_local_id: 9,
        booking_uuid_cache: bookingUuid,
        hotel_day_key: days[0],
        night_start: days[0],
        night_end: days[0],
        nightly_rate: 1,
        final_rate: 1,
      }),
    ]);
    // Explicit, classified failure — not a silent REPLACE/IGNORE merge.
    expect(dup.summary.success).toBe(0);
    expect(dup.summary.failed).toBe(1);
    expect(dup.results[0].status).toBe('duplicate');
    expect(dup.results[0].constraint).toBeTruthy();
    expect(dup.results[0].constraint).toMatch(
      /booking_uuid_cache|idx_booking_nights_booking_uuid_day/
    );
    // The distinct incoming record was not merged over the original.
    expect(await rowOf('booking_nights', dupUuid)).toBeNull();
    const original = await rowOf('booking_nights', nightUuids[0] as string);
    expect(Number(original?.final_rate)).toBe(50000);
    expect((await childrenSnapshot(bookingUuid)).nights).toHaveLength(2);
  });

  it('createRecord: duplicate local_uuid is a no-op; room_number collision throws', async () => {
    const db = new Database(env.DB);
    const uuid = uniqueUuid('room');
    await db.createRecord(
      'rooms',
      roomPayload({ local_uuid: uuid, room_number: 'REPLACE-101' }),
      'device-A'
    );
    const before = await rowOf('rooms', uuid);

    // Same UUID again (ON CONFLICT(local_uuid) DO NOTHING): the
    // stored row is neither replaced nor updated in place.
    await db.createRecord(
      'rooms',
      roomPayload({
        local_uuid: uuid,
        room_number: 'REPLACE-101',
        price: 999,
      }),
      'device-A'
    );
    const afterDup = await rowOf('rooms', uuid);
    expect(afterDup?.id).toBe(before?.id);
    expect(Number(afterDup?.price)).toBe(Number(before?.price));

    // Different UUID, same room_number: a different unique key must
    // surface explicitly, never silently ignore/merge (bare
    // INSERT OR IGNORE would have swallowed this).
    await expect(
      db.createRecord(
        'rooms',
        roomPayload({ room_number: 'REPLACE-101' }),
        'device-A'
      )
    ).rejects.toThrow(/UNIQUE constraint failed: rooms\.room_number/);
    const count = await env.DB.prepare(
      "SELECT COUNT(*) AS c FROM rooms WHERE room_number = 'REPLACE-101'"
    ).first<{ c: number }>();
    expect(count?.c).toBe(1);
  });
});
