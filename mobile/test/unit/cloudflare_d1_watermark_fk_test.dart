// اختبار انحدار علامة ماء رفع D1 ومطابقة FK:
// - صف تخطّاه الحارس/DO NOTHING (changes=0) يُحسب متجاوزاً لا مطبقاً،
//   وجدوله غير آمن لتقديم علامة الماء.
// - salary_withdrawals.employee_id المحلي 11 يُحلّ إلى معرّف D1
//   بالـemployee_uuid ثم بـemployees.employee_id النصي، حتى لو لم
//   يكن الموظف ضمن صفوف «التغييرات فقط» المرفوعة.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:marina_hotel_mobile/services/cloudflare_d1_service.dart';

const int kServerNow = 1800000000;

Map<String, dynamic> metaSet(int changes) => <String, dynamic>{
  'results': <dynamic>[],
  'meta': <String, dynamic>{'changes': changes},
};

void main() {
  test('صف متجاوز changes=0 لا يُحسب مطبقاً ولا يقدّم علامة الماء', () async {
    final client = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final sql = body['sql'] as String;
      if (sql.contains('UPDATE sync_clock')) {
        return http.Response(
          jsonEncode({
            'success': true,
            'result': [
              {
                'results': [
                  {'last_ts': kServerNow + 10, 'server_now': kServerNow},
                ],
              },
            ],
          }),
          200,
        );
      }
      if (sql.contains('INSERT INTO "payments"')) {
        // براغما + صف مطبق + صف تخطّاه الحارس.
        return http.Response(
          jsonEncode({
            'success': true,
            'result': [metaSet(0), metaSet(1), metaSet(0)],
          }),
          200,
        );
      }
      return http.Response('{"success":true,"result":[]}', 200);
    });
    final service = CloudflareD1Service(
      const CloudflareD1Config(accountId: 'a', databaseId: 'b', apiToken: 't'),
      client: client,
    );
    Map<String, Object?> payment(String uuid) => <String, Object?>{
      'id': uuid == 'p-1' ? 1 : 2,
      'local_uuid': uuid,
      'amount': 16000,
      'version': 1,
      'last_modified': kServerNow - 100,
      'updated_at': kServerNow - 100,
    };
    final result = await service.uploadData(
      overwrite: true,
      tables: [
        CloudflareD1SourceTable(
          name: 'payments',
          rowCount: 2,
          createSqlList: const [
            'CREATE TABLE payments (id INTEGER PRIMARY KEY AUTOINCREMENT, '
                'local_uuid TEXT UNIQUE, amount INTEGER, version INTEGER, '
                'last_modified INTEGER, updated_at INTEGER)',
          ],
          readChunk: (limit, offset) async => offset == 0
              ? [payment('p-1'), payment('p-2')]
              : const <Map<String, Object?>>[],
        ),
      ],
    );

    expect(result.ok, isTrue, reason: result.errors.join('؛ '));
    expect(result.rowsProcessed, 2);
    expect(result.rowsUploaded, 1);
    expect(result.rowsSkipped, 1);
    final stats = result.tableStats['payments']!;
    expect(stats.applied, 1);
    expect(stats.skipped, 1);
    expect(stats.watermarkSafe, isFalse);
  });

  test(
    'salary_withdrawals: الموظف المحلي 11 يُحلّ بالـUUID إلى معرّف D1',
    () async {
      final requests = <String>[];
      final client = MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final sql = body['sql'] as String;
        requests.add(sql);
        if (sql.contains('UPDATE sync_clock')) {
          return http.Response(
            jsonEncode({
              'success': true,
              'result': [
                {
                  'results': [
                    {'last_ts': kServerNow + 10, 'server_now': kServerNow},
                  ],
                },
              ],
            }),
            200,
          );
        }
        if (sql.contains('FROM "employees"') &&
            sql.contains('"local_uuid" IN')) {
          return http.Response(
            jsonEncode({
              'success': true,
              'result': [
                {
                  'results': [
                    {'local_uuid': 'emp-uuid-11', 'id': 267},
                  ],
                },
              ],
            }),
            200,
          );
        }
        if (sql.contains('INSERT INTO "salary_withdrawals"')) {
          return http.Response(
            jsonEncode({
              'success': true,
              'result': [metaSet(0), metaSet(1)],
            }),
            200,
          );
        }
        return http.Response('{"success":true,"result":[]}', 200);
      });
      final service = CloudflareD1Service(
        const CloudflareD1Config(
          accountId: 'a',
          databaseId: 'b',
          apiToken: 't',
        ),
        client: client,
      );
      final result = await service.uploadData(
        tables: [
          CloudflareD1SourceTable(
            name: 'salary_withdrawals',
            rowCount: 1,
            createSqlList: const [
              'CREATE TABLE salary_withdrawals '
                  '(id INTEGER PRIMARY KEY AUTOINCREMENT, '
                  'local_uuid TEXT UNIQUE, employee_id INTEGER '
                  'REFERENCES employees (id), employee_uuid TEXT, '
                  'amount INTEGER, version INTEGER, '
                  'last_modified INTEGER, updated_at INTEGER)',
            ],
            readChunk: (limit, offset) async => offset == 0
                ? [
                    <String, Object?>{
                      'id': 5,
                      'local_uuid': 'wd-1',
                      'employee_id': 11,
                      'employee_uuid': 'emp-uuid-11',
                      'amount': 5000,
                      'version': 1,
                      'last_modified': kServerNow - 100,
                      'updated_at': kServerNow - 100,
                    },
                  ]
                : const <Map<String, Object?>>[],
          ),
        ],
      );

      expect(result.ok, isTrue, reason: result.errors.join('؛ '));
      expect(result.rowsUploaded, 1);
      expect(result.rowsSkipped, 0);
      final insert = requests
          .expand((s) => s.split(';\n'))
          .map((s) => s.trim())
          .firstWhere((s) => s.startsWith('INSERT INTO "salary_withdrawals"'));
      // employee_id المرسل هو معرّف D1 ‏267 لا المحلي 11.
      expect(insert, contains('267'));
      expect(insert, contains("'emp-uuid-11'"));
    },
  );

  test('employees.employee_id النصي بديل عند غياب employee_uuid', () async {
    final client = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final sql = body['sql'] as String;
      if (sql.contains('UPDATE sync_clock')) {
        return http.Response(
          jsonEncode({
            'success': true,
            'result': [
              {
                'results': [
                  {'last_ts': kServerNow + 10, 'server_now': kServerNow},
                ],
              },
            ],
          }),
          200,
        );
      }
      if (sql.contains('CAST("employee_id" AS TEXT)')) {
        return http.Response(
          jsonEncode({
            'success': true,
            'result': [
              {
                'results': [
                  {'employee_id': '11', 'id': 267},
                ],
              },
            ],
          }),
          200,
        );
      }
      if (sql.contains('INSERT INTO "salary_withdrawals"')) {
        return http.Response(
          jsonEncode({
            'success': true,
            'result': [metaSet(0), metaSet(1)],
          }),
          200,
        );
      }
      return http.Response('{"success":true,"result":[]}', 200);
    });
    final service = CloudflareD1Service(
      const CloudflareD1Config(accountId: 'a', databaseId: 'b', apiToken: 't'),
      client: client,
    );
    final result = await service.uploadData(
      tables: [
        CloudflareD1SourceTable(
          name: 'salary_withdrawals',
          rowCount: 1,
          createSqlList: const [
            'CREATE TABLE salary_withdrawals '
                '(id INTEGER PRIMARY KEY AUTOINCREMENT, '
                'local_uuid TEXT UNIQUE, employee_id INTEGER '
                'REFERENCES employees (id), employee_uuid TEXT, '
                'amount INTEGER, version INTEGER, '
                'last_modified INTEGER, updated_at INTEGER)',
          ],
          readChunk: (limit, offset) async => offset == 0
              ? [
                  <String, Object?>{
                    'id': 5,
                    'local_uuid': 'wd-1',
                    'employee_id': 11,
                    'employee_uuid': null,
                    'amount': 5000,
                    'version': 1,
                    'last_modified': kServerNow - 100,
                    'updated_at': kServerNow - 100,
                  },
                ]
              : const <Map<String, Object?>>[],
        ),
      ],
    );

    expect(result.ok, isTrue, reason: result.errors.join('؛ '));
    expect(result.rowsUploaded, 1);
    expect(result.rowsSkipped, 0);
  });
}
