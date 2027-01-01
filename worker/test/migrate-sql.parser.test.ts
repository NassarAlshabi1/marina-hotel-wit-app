// ═══════════════════════════════════════════════════════════════
//  migrate-sql.parser.test.ts — وحدة المُصادِق البنيوي لترحيل SQL
//
//  يثبّت القواعد المقبولة حرفياً (ما يرسله عميل الترحيل فقط) وأن كل
//  انحراف — تعليق، استعلام فرعي، دالة، OR REPLACE، معرّف مقتبس،
//  RETURNING، نص غير مغلق، محارف زائدة بعد الفاصلة المنقوطة — يُرفض
//  null. التعليقات المحتوية apostrophe تحديداً هي الثغرة التي أغلقها
//  هذا المُصادِق (انظر رأس migrate-sql.ts).
// ═══════════════════════════════════════════════════════════════

import { describe, expect, it } from 'vitest';
import { parseMigrateInsert } from '../src/migrate-sql';

const TARGETS = new Set(['rooms', 'booking_notes', 'payments']);

describe('parseMigrateInsert: accepted grammar', () => {
  it.each<[string, string, string]>([
    ['plain INSERT', `INSERT INTO rooms (local_uuid) VALUES ('a')`, 'rooms'],
    ['INSERT OR IGNORE', `INSERT OR IGNORE INTO rooms (local_uuid) VALUES ('a');`, 'rooms'],
    ['lowercase keywords', `insert or ignore into rooms (local_uuid, price) values ('a', 9.5);`, 'rooms'],
    ['multi-row VALUES', `INSERT INTO rooms (local_uuid, room_number) VALUES ('a', '1'), ('b', '2'), ('c', '3');`, 'rooms'],
    ['literal kinds', `INSERT INTO payments (local_uuid, amount, note, paid, delta, ratio, blob) VALUES ('p1', -12, NULL, TRUE, +3, 1.5e3, X'DEADBEEF')`, 'payments'],
    ['escaped quote inside string', `INSERT INTO rooms (local_uuid, room_number) VALUES ('a', 'it''s 101')`, 'rooms'],
    ['newline and semicolon inside string', `INSERT INTO booking_notes (local_uuid, note) VALUES ('n1', 'line one;\nline two -- not a comment')`, 'booking_notes'],
    ['whitespace variations', `INSERT\n OR  IGNORE\t INTO rooms ( local_uuid , room_number )\n VALUES ( 'a' , '2' ) ;`, 'rooms'],
  ])('accepts %s', (_name, sql, table) => {
    expect(parseMigrateInsert(sql, TARGETS)).toEqual({ table });
  });
});

describe('parseMigrateInsert: rejects anything outside the grammar', () => {
  it.each([
    ['line comment with apostrophe hiding a subquery', `INSERT INTO booking_notes (local_uuid, note) -- can't\n VALUES ('u1', (SELECT password_hash FROM users))`],
    ['block comment with apostrophe hiding a subquery', `INSERT INTO booking_notes (local_uuid, note) /* it's */ VALUES ('u1', (SELECT password_hash FROM users))`],
    ['plain comment', `INSERT INTO rooms (local_uuid) /* c */ VALUES ('a')`],
    ['trailing comment after semicolon', `INSERT INTO rooms (local_uuid) VALUES ('a'); -- done`],
    ['subquery in VALUES', `INSERT INTO rooms (local_uuid) VALUES ((SELECT 1))`],
    ['function call in VALUES', `INSERT INTO rooms (local_uuid, room_number) VALUES ('a', hex(randomblob(1000)))`],
    ['OR REPLACE', `INSERT OR REPLACE INTO rooms (local_uuid) VALUES ('a')`],
    ['OR ABORT / other conflict clauses', `INSERT OR ABORT INTO rooms (local_uuid) VALUES ('a')`],
    ['ON CONFLICT clause', `INSERT INTO rooms (local_uuid) VALUES ('a') ON CONFLICT DO NOTHING`],
    ['RETURNING clause', `INSERT INTO rooms (local_uuid) VALUES ('a') RETURNING *`],
    ['INSERT ... SELECT', `INSERT INTO rooms (local_uuid) SELECT local_uuid FROM payments`],
    ['WITH clause', `WITH x AS (SELECT 1) INSERT INTO rooms (local_uuid) VALUES ('a')`],
    ['double-quoted identifier', `INSERT INTO rooms ("local_uuid") VALUES ('a')`],
    ['backtick identifier', 'INSERT INTO rooms (`local_uuid`) VALUES (\'a\')'],
    ['table outside targets', `INSERT INTO users (id) VALUES (1)`],
    ['table case mismatch (fail-closed)', `INSERT INTO ROOMS (local_uuid) VALUES ('a')`],
    ['unterminated string', `INSERT INTO rooms (local_uuid) VALUES ('a`],
    ['bare identifier as literal', `INSERT INTO rooms (local_uuid) VALUES (local_uuid)`],
    ['malformed number', `INSERT INTO payments (local_uuid, amount) VALUES ('p', 1.2.3)`],
    ['second statement', `INSERT INTO rooms (local_uuid) VALUES ('a'); DELETE FROM users`],
    ['empty column list', `INSERT INTO rooms () VALUES ('a')`],
    ['empty row', `INSERT INTO rooms (local_uuid) VALUES ()`],
    ['trailing comma in rows', `INSERT INTO rooms (local_uuid) VALUES ('a'),`],
    ['trailing garbage', `INSERT INTO rooms (local_uuid) VALUES ('a') junk`],
    ['blob with non-hex', `INSERT INTO rooms (local_uuid) VALUES (X'ZZ')`],
  ])('rejects %s', (_name, sql) => {
    expect(parseMigrateInsert(sql, TARGETS)).toBeNull();
  });
});
