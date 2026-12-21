// ignore_for_file: lines_longer_than_80_chars

// test/neww/cloudflare_conversion_contract_test.dart
//
// ✅ عقد التحويل الكامل إلى Cloudflare — الملف الذي يثبّت كل أركان
// التحويل من الباك إند القديم (Appwrite/Firebase) إلى Cloudflare:
//
//   ١. الواردات والرموز (imports & code symbols):
//      ملفات سطح التحويل (cloudflare_config / worker_endpoints /
//      cloudflare_d1_service / cloudflare_direct_api_service /
//      cloudflare_d1_identity_validator) لا تستورد أي رمز من
//      Appwrite أو Firebase — والرموز العامة (CloudflareConfig،
//      WorkerEndpoints، CloudflareD1Service، CloudflareD1Settings،
//      CloudflareD1IdentityValidator) كلها متاحة من هذا الاختبار
//      بلا أي ورد من SDK القديم. هذا الملف نفسه دليل حي: وارِداته
//      كلها سحابية خالصة.
//
//   ٢. مفاتيح SharedPreferences:
//      cf_custom_worker_url / cf_worker_active_url (WorkerEndpoints)
//      و cf_username_override / cf_password_override (CloudflareConfig)
//      — كلها بنمط cf_* وتُختبر بالقيمة الخام من التخزين.
//
//   ٣. نقاط النهاية (API endpoints):
//      - api.cloudflare.com/client/v4:
//          GET /accounts/{accountId}/tokens/verify   (توكنات الحساب cfat_)
//          GET /accounts (اكتشاف معرّف الحساب)
//          GET /accounts/{accountId}/d1/database     (سرد قواعد D1)
//          POST /accounts/{accountId}/d1/database/{db}/query (SQL)
//      - نقاط الـ Worker: مخصّص المستخدم ← المخصّص المدمج
//        (api.adenmarina.dpdns.org) ← الجسر (pages.dev) ←
//        workers.dev أخيراً، والطلبات خارج عائلة الـ Worker
//        لا تُدار تدويراً.
//      ثوابت الحساب/القاعدة هنا هي القيم الموثقة حياً من جلسة التحقق
//      بتوكن cfat_ الحقيقي (2026-11): الحساب 81a73bba… والقاعدة
//      marina-hotel-db (607f1090…).
//
//   ٤. حقول snake_case: الحقول المشتركة الـ 17 للمزامنة تصل D1 بأسماء
//      snake_case صافية (local_uuid، server_id، created_at…) والجداول
//      المحلية تحملها فعلياً كأعمدة (PRAGMA table_info).
//
//   ٥. التحقق من uuid: مدقق الهوية ما قبل الرفع يرفض صفوفاً بلا
//      local_uuid صالح أو هويات مكررة بعد التطبيع، ويقبل uuid بصيغة
//      RFC 4122 v4 فقط كهوية محمولة بين الأجهزة.
//
// الاستخدام: flutter test test/neww/cloudflare_conversion_contract_test.dart

import 'dart:convert';
import 'dart:io' show File;

import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:marina_hotel_mobile/services/cloudflare_config.dart';
import 'package:marina_hotel_mobile/services/cloudflare_d1_identity_validator.dart';
import 'package:marina_hotel_mobile/services/cloudflare_d1_service.dart';
import 'package:marina_hotel_mobile/services/cloudflare_direct_api_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/worker_endpoints.dart';
import 'package:marina_hotel_mobile/utils/env.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// معرّف الحساب كما وثّقته الجلسة الحية بتوكن cfat_ (GET /accounts).
const String kContractAccountId = '81a73bba9acc1de5693ff929d0a372ce';

/// قاعدة D1 الموثقة حياً: marina-hotel-db.
const String kContractDatabaseId = '607f1090-83b1-4281-975f-d81b8f6154e7';

/// اسم قاعدة D1 كما أعادته API الحية.
const String kContractDatabaseName = 'marina-hotel-db';

/// توكن شكلي بنمط cfat_ (توكن حساب) — بلا سر حقيقي؛ الاختبار hermetic
/// لا يتصل بالشبكة إطلاقاً.
const String kContractApiToken = 'cfat_contract_test_token';

/// ملفات سطح التحويل التي يُفحص وارِدُها (لا Appwrite/Firebase بعدها).
const List<String> kConversionSurfaceFiles = <String>[
  'lib/services/cloudflare_config.dart',
  'lib/services/worker_endpoints.dart',
  'lib/services/cloudflare_d1_service.dart',
  'lib/services/cloudflare_direct_api_service.dart',
  'lib/services/cloudflare_d1_identity_validator.dart',
];

/// الحقول المشتركة الـ 17 للمزامنة: اسم Dart (camelCase) → عمود D1
/// (snake_case). أي انحراف = فشل الاختبار قبل أن تصل أعمدة خاطئة إلى D1.
const Map<String, String> kContractSnakeCaseFields = <String, String>{
  'localUuid': 'local_uuid',
  'serverId': 'server_id',
  'createdAt': 'created_at',
  'updatedAt': 'updated_at',
  'deletedAt': 'deleted_at',
  'lastModified': 'last_modified',
  'origin': 'origin',
  'createdAtIso': 'created_at_iso',
  'updatedAtIso': 'updated_at_iso',
  'deletedAtIso': 'deleted_at_iso',
  'createdAtEpoch': 'created_at_epoch',
  'lastModifiedEpoch': 'last_modified_epoch',
  'version': 'version',
  'vectorClock': 'vector_clock',
  'idempotencyKey': 'idempotency_key',
  'syncTimestamp': 'sync_timestamp',
  'deviceId': 'device_id',
};

/// صيغة uuid v4 (RFC 4122) — الهوية المحمولة الوحيدة المقبولة بين الأجهزة.
final RegExp kUuidV4Pattern = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);

/// عميل HTTP مُسجِّل — يسجّل المسارات وترويسة التوكن وأجسام POST،
/// ويردّ باستجابات JSON مُحكمة (نفس نمط اختبارات الخدمة القائمة).
class _RecordingCloudflareClient extends http.BaseClient {
  _RecordingCloudflareClient(this.handler);

  final Future<http.Response> Function(Uri uri) handler;
  final List<Uri> requested = <Uri>[];
  final List<String> authHeaders = <String>[];
  final List<String> postBodies = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requested.add(request.url);
    final auth = request.headers['Authorization'];
    if (auth != null) authHeaders.add(auth);
    if (request is http.Request && request.body.isNotEmpty) {
      postBodies.add(request.body);
    }
    final response = await handler(request.url);
    return http.StreamedResponse(
      Stream.value(response.bodyBytes),
      response.statusCode,
      contentLength: response.bodyBytes.length,
      headers: response.headers,
    );
  }
}

http.Response _json(Object body, [int status = 200]) => http.Response(
  jsonEncode(body),
  status,
  headers: <String, String>{'content-type': 'application/json'},
);

/// موجّه استجابات مسار probe() لخدمة D1 — يحاكي سلوك API الحي:
/// توكن نشط + قائمة قواعد تحتوي marina-hotel-db + استعلام SELECT 1 ناجح.
_RecordingCloudflareClient _d1ProbeClient() {
  return _RecordingCloudflareClient((uri) {
    final path = uri.path;
    if (path.endsWith('/tokens/verify')) {
      return Future.value(
        _json(<String, Object>{
          'success': true,
          'result': <String, Object>{
            'id': '0584f546b2a9dc812bce137655db261f',
            'status': 'active',
          },
        }),
      );
    }
    if (path.endsWith('/d1/database') && uri.query.contains('per_page')) {
      return Future.value(
        _json(<String, Object>{
          'success': true,
          'result': <String, Object>{
            'results': <Object>[
              <String, Object>{
                'uuid': kContractDatabaseId,
                'name': kContractDatabaseName,
                'file_size': 7331840,
              },
            ],
          },
        }),
      );
    }
    if (path.endsWith('/query')) {
      return Future.value(
        _json(<String, Object>{
          'success': true,
          'result': <Object>[
            <String, Object>{
              'results': <Object>[
                <String, Object>{'ok': 1},
              ],
            },
          ],
        }),
      );
    }
    return Future.value(
      _json(<String, Object>{
        'success': false,
        'errors': <Object>[
          <String, Object>{'code': 404, 'message': 'unrouted'},
        ],
      }, 404),
    );
  });
}

/// موجّه مسار توكن الحساب cfat_ — يحاكي حرفياً السلوك الموثق حياً:
/// /user/tokens/verify يرفض برمز 1000 رغم صحة التوكن، ثم اكتشاف الحساب
/// عبر GET /accounts، ثم نجاح نقطة الحساب /accounts/{id}/tokens/verify.
_RecordingCloudflareClient _cfatAccountTokenClient() {
  return _RecordingCloudflareClient((uri) {
    final path = uri.path;
    if (path.endsWith('/user/tokens/verify')) {
      return Future.value(
        _json(<String, Object>{
          'success': false,
          'errors': <Object>[
            <String, Object>{'code': 1000, 'message': 'Invalid API Token'},
          ],
        }, 401),
      );
    }
    if (path.endsWith('/accounts')) {
      return Future.value(
        _json(<String, Object>{
          'success': true,
          'result': <Object>[
            <String, Object>{
              'id': kContractAccountId,
              'name': "Adenmarina2@gmail.com's Account",
            },
          ],
        }),
      );
    }
    if (path.endsWith('/tokens/verify')) {
      return Future.value(
        _json(<String, Object>{
          'success': true,
          'result': <String, Object>{
            'id': '0584f546b2a9dc812bce137655db261f',
            'status': 'active',
          },
        }),
      );
    }
    if (path.contains('/d1/database')) {
      return Future.value(
        _json(<String, Object>{
          'success': true,
          'result': <Object>[
            <String, Object>{
              'uuid': kContractDatabaseId,
              'name': kContractDatabaseName,
              'file_size': 7331840,
            },
          ],
        }),
      );
    }
    return Future.value(
      _json(<String, Object>{
        'success': false,
        'errors': <Object>[
          <String, Object>{'code': 404, 'message': 'unrouted'},
        ],
      }, 404),
    );
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    WorkerEndpoints.resetForTests();
    CloudflareConfig.resetCredentialOverridesForTests();
  });

  tearDown(() {
    WorkerEndpoints.resetForTests();
    CloudflareConfig.resetCredentialOverridesForTests();
  });

  // ════════════════════════════════════════════════════════════════
  //  ١ — الواردات والرموز
  // ════════════════════════════════════════════════════════════════
  group('١ — الواردات والرموز (بلا Appwrite/Firebase)', () {
    test('ملفات سطح التحويل موجودة ولا تستورد Appwrite أو Firebase', () {
      for (final path in kConversionSurfaceFiles) {
        final file = File(path);
        expect(
          file.existsSync(),
          isTrue,
          reason: 'ملف سطح التحويل مفقود: $path',
        );
        final src = file.readAsStringSync();
        expect(
          src.contains('package:appwrite'),
          isFalse,
          reason: '$path ما زال يستورد Appwrite',
        );
        expect(
          src.contains('package:firebase'),
          isFalse,
          reason: '$path ما زال يستورد Firebase',
        );
      }
    });

    test(
      'رموز الخدمات المحوّلة متاحة من هذا الاختبار بسلسلة Cloudflare فقط',
      () {
        // إن غاب أي رمز أو تغيّر اسمه فشل الترجمة هنا قبل أي عقد آخر.
        expect(CloudflareConfig.workerUrl, isA<String>());
        expect(CloudflareConfig.entityToTable, isA<Map<String, String>>());
        expect(WorkerEndpoints.active, isA<String>());
        expect(WorkerEndpoints.builtin, isA<String>());
        expect(WorkerEndpoints.relay, isA<String>());
        expect(
          const CloudflareD1Config(
            accountId: kContractAccountId,
            databaseId: kContractDatabaseId,
            apiToken: kContractApiToken,
          ).isComplete,
          isTrue,
        );
        expect(
          const CloudflareD1Config(
            accountId: '',
            databaseId: '',
            apiToken: '',
          ).isComplete,
          isFalse,
        );
      },
    );

    test(
      'ثوابت الحساب/القاعدة المدمجة في التطبيق تطابق القيم الموثقة حياً',
      () {
        // قيم الجلسة الحية بتوكن cfat_ الحقيقي — تثبيت الهوية عبر الأجهزة.
        expect(CloudflareD1Settings.knownAccountId, kContractAccountId);
        expect(CloudflareD1Settings.knownDatabaseId, kContractDatabaseId);
      },
    );
  });

  // ════════════════════════════════════════════════════════════════
  //  ٢ — مفاتيح SharedPreferences
  // ════════════════════════════════════════════════════════════════
  group('٢ — مفاتيح SharedPreferences (cf_*)', () {
    test('أسماء المفاتيح ثابتة بالنمط cf_*', () {
      expect(WorkerEndpoints.customUrlKey, 'cf_custom_worker_url');
      expect(WorkerEndpoints.activeUrlKey, 'cf_worker_active_url');
      expect(CloudflareConfig.usernameOverrideKey, 'cf_username_override');
      expect(CloudflareConfig.passwordOverrideKey, 'cf_password_override');
    });

    test('cf_custom_worker_url يتصدر نقاط الـ Worker عند وجوده', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        WorkerEndpoints.customUrlKey: 'https://marina.example.com',
      });
      final sp = await SharedPreferences.getInstance();
      await WorkerEndpoints.load(prefs: sp);

      expect(WorkerEndpoints.hasCustom, isTrue);
      expect(WorkerEndpoints.active, 'https://marina.example.com');
      // كل بُناة الروابط تقرأ هذه النقطة الفعّالة — الشفافية الكاملة.
      expect(CloudflareConfig.workerUrl, 'https://marina.example.com');
    });

    test('cf_worker_active_url يستعيد آخر نقطة ناجحة (sticky)', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        WorkerEndpoints.activeUrlKey: Env.cloudflareRelayUrl,
      });
      final sp = await SharedPreferences.getInstance();
      await WorkerEndpoints.load(prefs: sp);

      expect(WorkerEndpoints.active, Env.cloudflareRelayUrl);
    });

    test('cf_username_override يعطي دخول المزامنة أولوية على المدمج', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        CloudflareConfig.usernameOverrideKey: 'sync_service',
      });
      await CloudflareConfig.loadCredentialOverrides();

      expect(CloudflareConfig.username, 'sync_service');
      expect(CloudflareConfig.hasCredentialOverrides, isTrue);
    });

    test(
      'بلا مفاتيح محفوظة: النطاق المخصّص المدمج أولاً — والرابط الفعّال من الحياكة',
      () async {
        final sp = await SharedPreferences.getInstance();
        await WorkerEndpoints.load(prefs: sp);

        expect(WorkerEndpoints.hasCustom, isFalse);
        // بلا sticky: أول مرشح مسجّل هو النطاق المخصّص المدمج
        // (مطابقة Kotlin)، ثم الجسر، وworkers.dev أخيراً.
        expect(
          Env.cloudflareCustomDomainUrl,
          'https://api.adenmarina.dpdns.org',
        );
        expect(WorkerEndpoints.active, Env.cloudflareCustomDomainUrl);
      },
    );
  });

  // ════════════════════════════════════════════════════════════════
  //  ٣ — نقاط النهاية
  // ════════════════════════════════════════════════════════════════
  group('٣ — نقاط النهاية (api.cloudflare.com + Worker)', () {
    test(
      'probe(): توكن الحساب + سرد قواعد D1 + SELECT 1 عبر المسارات الصحيحة',
      () async {
        final client = _d1ProbeClient();
        const config = CloudflareD1Config(
          accountId: CloudflareD1Settings.knownAccountId,
          databaseId: CloudflareD1Settings.knownDatabaseId,
          apiToken: kContractApiToken,
        );
        final service = CloudflareD1Service(config, client: client);

        final probe = await service.probe();

        // العقد الوظيفي للفحص
        expect(
          probe.tokenValid,
          isTrue,
          reason: 'توكن الحساب يجب أن يكون نشطاً',
        );
        expect(probe.accountReachable, isTrue);
        expect(probe.databaseReachable, isTrue);
        expect(probe.databaseName, kContractDatabaseName);
        expect(probe.databases, hasLength(1));
        // الكتابة الإدارية المباشرة معطلة عمداً — المزامنة عبر Worker فقط.
        expect(probe.dmlAllowed, isFalse);
        expect(probe.ddlAllowed, isFalse);
        expect(probe.dmlError, isNotNull);
        expect(probe.fatalError, isNull);

        // عقد نقاط النهاية حرفياً
        expect(
          client.requested.map((u) => u.host).toSet(),
          <String>{'api.cloudflare.com'},
          reason: 'كل الطلبات يجب أن تذهب إلى api.cloudflare.com',
        );
        expect(
          client.requested.every((u) => u.path.startsWith('/client/v4/')),
          isTrue,
          reason: 'القاعدة api.cloudflare.com/client/v4',
        );
        final paths = client.requested.map((u) => u.path).toList();
        expect(
          paths,
          contains('/client/v4/accounts/${config.accountId}/tokens/verify'),
        );
        expect(
          paths,
          contains('/client/v4/accounts/${config.accountId}/d1/database'),
        );
        expect(
          paths,
          contains(
            '/client/v4/accounts/${config.accountId}/d1/database/${config.databaseId}/query',
          ),
        );
        // سرد القواعد يطلب per_page
        expect(
          client.requested.any(
            (u) =>
                u.path.endsWith('/d1/database') && u.query.contains('per_page'),
          ),
          isTrue,
        );
        // جسم استعلام القراءة هو SELECT 1 حرفياً
        expect(
          client.postBodies.any((b) => b.contains('SELECT 1')),
          isTrue,
          reason: 'فحص القراءة يجب أن يبقى SELECT 1 فقط',
        );
        // الترويسة توكن Bearer بشكل cfat_
        expect(client.authHeaders, everyElement('Bearer $kContractApiToken'));
      },
    );

    test(
      'توكن الحساب cfat_: /user يرفض (1000) ثم /accounts يكتشف ثم نقطة الحساب تنجح',
      () async {
        final client = _cfatAccountTokenClient();
        final service = CloudflareDirectApiService(
          const CloudflareD1Config(
            accountId: '', // فارغ عمداً → يفرض الاكتشاف عبر GET /accounts
            databaseId: kContractDatabaseId,
            apiToken: kContractApiToken,
          ),
          client: client,
        );

        final result = await service.verifyToken();

        expect(result.ok, isTrue);
        expect(result.status, 'active');
        expect(result.tokenId, '0584f546b2a9dc812bce137655db261f');
        // نقطة الحساب هي مصدر الحقيقة لتوكنات cfat_ — لا /user
        expect(result.endpoint, '/accounts/$kContractAccountId/tokens/verify');
        expect(result.discoveredAccountId, kContractAccountId);
        expect(result.discoveredAccountName, "Adenmarina2@gmail.com's Account");
        expect(result.errors, isEmpty);

        // تسلسل المسارات: /user (رفض) → /accounts (اكتشاف) → نقطة الحساب (نجاح)
        final paths = client.requested.map((u) => u.path).toList();
        expect(paths, contains('/client/v4/user/tokens/verify'));
        expect(paths, contains('/client/v4/accounts'));
        expect(
          paths,
          contains('/client/v4/accounts/$kContractAccountId/tokens/verify'),
        );
        expect(client.authHeaders, everyElement('Bearer $kContractApiToken'));
      },
    );

    test('مرشحو نقاط الـ Worker: مخصّص المستخدم، المخصّص المدمج، الجسر، '
        'ثم workers.dev أخيراً', () async {
      final sp = await SharedPreferences.getInstance();
      await sp.setString(
        WorkerEndpoints.customUrlKey,
        'https://marina.example.com',
      );
      await WorkerEndpoints.load(prefs: sp);

      final candidates = WorkerEndpoints.candidatesFor(
        Uri.parse('https://marina.example.com/health'),
      );
      // المرشح الأول هو الطلب نفسه (محاولة صفر كلفة إعادة كتابة)،
      // ثم النطاق المخصّص المدمج، فالجسر، وworkers.dev ملاذاً أخيراً.
      expect(
        candidates.map((u) => u.toString()).toList(),
        <String>[
          'https://marina.example.com/health',
          Env.cloudflareCustomDomainUrl,
          Env.cloudflareRelayUrl,
          WorkerEndpoints.builtin,
        ],
      );

      // طلب خارج عائلة الـ Worker لا يُدار تدويراً إطلاقاً
      final outside = WorkerEndpoints.candidatesFor(
        Uri.parse('https://api.cloudflare.com/client/v4/user'),
      );
      expect(outside, hasLength(1));
      expect(
        outside.single.toString(),
        'https://api.cloudflare.com/client/v4/user',
      );
    });
  });

  // ════════════════════════════════════════════════════════════════
  //  ٤ — حقول snake_case
  // ════════════════════════════════════════════════════════════════
  group('٤ — حقول snake_case', () {
    test('خريطة الحقول الـ 17 مكتملة وكل هدفها snake_case خالص', () {
      expect(kContractSnakeCaseFields, hasLength(17));
      for (final entry in kContractSnakeCaseFields.entries) {
        expect(
          entry.value,
          equals(entry.value.toLowerCase()),
          reason: '${entry.key} → ${entry.value}: الهدف يجب أن يكون snake_case',
        );
        expect(
          entry.value.contains(RegExp('[A-Z]')),
          isFalse,
          reason: '${entry.key}: لا أحرف كبيرة في اسم عمود D1',
        );
        // المصدر camelCase (بلا شرطة سفلية) عدا الأحادية
        expect(
          entry.key.contains('_'),
          isFalse,
          reason: '${entry.key}: اسم حقل Dart يجب أن يكون camelCase',
        );
      }
    });

    test(
      'خريطة الكيان → جدول D1: كلها snake_case مع استثناء القائمة السوداء',
      () {
        const map = CloudflareConfig.entityToTable;
        expect(map, isNotEmpty);
        for (final entry in map.entries) {
          expect(
            entry.value,
            matches(RegExp(r'^[a-z0-9_]+$')),
            reason: '${entry.key} → ${entry.value}: اسم جدول غير snake_case',
          );
        }
        // استثناء موثق: الجدول المحلي blacklist_entries مقابل جدول D1 blacklist
        expect(map['blacklist'], 'blacklist_entries');
        expect(map['bookings'], 'bookings');
        expect(map['payments'], 'payments');
      },
    );

    test('ترتيب الترحيل يحترم تبعيات FK — الآباء قبل الأبناء', () {
      const order = CloudflareConfig.migrationOrder;
      expect(order.indexOf('rooms'), lessThan(order.indexOf('bookings')));
      expect(order.indexOf('bookings'), lessThan(order.indexOf('payments')));
      expect(
        order.indexOf('employees'),
        lessThan(order.indexOf('salary_payments')),
      );
    });

    test(
      'أعمدة الجداول المحلية تحمل الحقول الـ 17 بأسماء snake_case فعلياً',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);

        Future<Set<String>> tableColumns(String table) async {
          final rows = await db
              .customSelect("SELECT name FROM pragma_table_info('$table')")
              .get();
          return rows.map((r) => r.data['name'].toString()).toSet();
        }

        for (final table in <String>[
          'bookings',
          'payments',
          'employees',
          'rooms',
        ]) {
          final cols = await tableColumns(table);
          for (final snake in kContractSnakeCaseFields.values) {
            expect(
              cols.contains(snake),
              isTrue,
              reason:
                  '$table ينقصه العمود $snake — ما يصل D1 يجب أن يطابق المخطط',
            );
          }
        }

        // عينة من أعمدة الأعمال بصيغة snake_case أيضاً
        final bookingsCols = await tableColumns('bookings');
        expect(
          bookingsCols,
          containsAll(<String>['room_number', 'guest_name', 'guest_phone']),
        );
      },
    );
  });

  // ════════════════════════════════════════════════════════════════
  //  ٥ — التحقق من uuid
  // ════════════════════════════════════════════════════════════════
  group('٥ — التحقق من uuid', () {
    late AppDatabase db;
    const int kNow = 1791500000;

    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    Future<int> seedEmployee(String? localUuid) async {
      return db
          .into(db.employees)
          .insert(
            EmployeesCompanion(
              name: const d.Value('موظف عقد التحويل'),
              basicSalary: const d.Value(1000),
              status: const d.Value('active'),
              hireDate: const d.Value('2025-01-01'),
              localUuid: d.Value(localUuid ?? ''),
              createdAt: const d.Value(kNow),
              updatedAt: const d.Value(kNow),
              lastModified: const d.Value(kNow),
            ),
          );
    }

    test('uuid المولد بمعامل uuid يطابق صيغة RFC 4122 v4', () {
      const generator = Uuid();
      for (var i = 0; i < 5; i++) {
        final uuid = generator.v4();
        expect(
          uuid,
          matches(kUuidV4Pattern),
          reason: 'المولد يجب أن ينتج uuid v4 صالحاً كهوية محمولة',
        );
      }
      // المعرّفات المحلية القديمة ليست uuid محمولة — تفرض مرحلة backfill
      expect(kUuidV4Pattern.hasMatch('legacy-101'), isFalse);
      expect(kUuidV4Pattern.hasMatch(''), isFalse);
    });

    test('هويات uuid سلينة تمر عبر مدقق ما قبل الرفع بلا ملاحظات', () async {
      await seedEmployee(const Uuid().v4());
      await seedEmployee(const Uuid().v4());

      final issues = await CloudflareD1IdentityValidator.inspect(
        db: db,
        selectedTables: const <String>{'employees'},
      );
      expect(
        issues.where((i) => i.startsWith('employees')),
        isEmpty,
        reason: 'هوية local_uuid سليمة يجب أن تمر بلا اعتراض',
      );
    });

    test('صف بلا local_uuid صالح يُرفض قبل أي رفع', () async {
      await seedEmployee('');

      final issues = await CloudflareD1IdentityValidator.inspect(
        db: db,
        selectedTables: const <String>{'employees'},
      );
      expect(issues, isNotEmpty);
      expect(
        issues.any((i) => i.contains('بلا local_uuid صالح')),
        isTrue,
        reason: 'المدقق يجب أن يعترض صراحة على الهوية الفارغة',
      );
    });

    test('هوية uuid مكررة بعد التطبيع (مسافات/حالة) تُرفض', () async {
      await seedEmployee('dup-uuid-a');
      await seedEmployee(' dup-uuid-a ');

      final issues = await CloudflareD1IdentityValidator.inspect(
        db: db,
        selectedTables: const <String>{'employees'},
      );
      expect(
        issues.any((i) => i.contains('مكررة')),
        isTrue,
        reason: 'التطبيع LOWER(TRIM()) يجب أن يكشف التكرار',
      );
    });
  });
}
