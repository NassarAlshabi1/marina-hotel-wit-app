// test/neww/unit/cloudflare_d1_upload_fields_test.dart
//
// ✅ اختبار انحدار لتثبيت خرائط الحقول في قسم الرفع إلى Cloudflare D1
// (شاشة الإعدادات → النسخ الاحتياطي والاستعادة → تبويب Cloudflare D1).
//
// ⚠️ تحديث المعمارية (فرع cloudflare-payments-performance):
// الرفع الإداري المباشر إلى D1 (CloudflareD1Service.uploadData) معطّل نهائياً —
// كان يكتب INSERT خارج عقد المزامنة فيمكنه استبدال صف أحدث وحذف معلومات
// الساعة المتجهة/الإصدار. الكتابة السحابية المسموحة تمر حصراً عبر
// CloudflareD1PushMirror وWorker sync.
// لذلك يثبّت هذا الملف الآن:
//   1) عقد التعطيل — uploadData يفشل فوراً بـ UnsupportedError قبل أي HTTP.
//   2) أعمدة مخطط drift — الحقول العامة الـ 17 بصيغة snake_case لكل جدول
//      مزامنة (نفس ما تقرؤه مسارات المرآة بـ SELECT * بلا تحويل):
//
//   localUuid → local_uuid            serverId → server_id
//   createdAt → created_at            updatedAt → updated_at
//   deletedAt → deleted_at            lastModified → last_modified
//   origin → origin                   createdAtIso → created_at_iso
//   updatedAtIso → updated_at_iso     deletedAtIso → deleted_at_iso
//   createdAtEpoch → created_at_epoch
//   lastModifiedEpoch → last_modified_epoch
//   version → version                 vectorClock → vector_clock
//   idempotencyKey → idempotency_key  syncTimestamp → sync_timestamp
//   deviceId → device_id
//
//   3) ثوابت الفلترة F1/F2 وبناء صفوف app_users التركيبية وsliceRows —
//      الأجزاء الحية من المسار في lib.
//
// إذا أعاد أحد توليد drift بصياغة أعمدة مختلفة (مثلاً camelCase) فسيفشل
// هذا الاختبار قبل وصول أعمدة خاطئة إلى قاعدة D1.
//
// الاستخدام: flutter test test/neww/unit/cloudflare_d1_upload_fields_test.dart

import 'dart:convert';

import 'package:drift/drift.dart' show Value, Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/screens/settings/backup/tabs/cloudflare_d1_tab.dart';
import 'package:marina_hotel_mobile/services/cloudflare_config.dart';
import 'package:marina_hotel_mobile/services/cloudflare_d1_app_users_source.dart';
import 'package:marina_hotel_mobile/services/cloudflare_d1_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';

/// الخريطة المرجعية — اسم الحقل بصيغة Dart/Appwrite (camelCase) إلى اسم
/// عمود SQLite/D1 المتوقع (snake_case). أي انحراف = فشل الاختبار.
const Map<String, String> kExpectedSyncFieldMapping = <String, String>{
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
  });

  tearDown(() async {
    await db.close();
  });

  /// قراءة أسماء أعمدة جدول كما هي فعلياً في SQLite (نفس ما يصل D1).
  Future<Set<String>> tableColumns(String table) async {
    final rows = await db
        .customSelect("SELECT name FROM pragma_table_info('$table')")
        .get();
    return rows.map((r) => r.data['name'].toString()).toSet();
  }

  test('خريطة الحقول الـ 17 مكتملة وصحيحة كمرجع للاختبار', () {
    // حماية من التعديل العارض للخريطة المرجعية نفسها.
    expect(kExpectedSyncFieldMapping, hasLength(17));
    for (final entry in kExpectedSyncFieldMapping.entries) {
      final snake = entry.value;
      // كل اسم هدف يجب أن يكون snake_case خالصاً (بلا أحرف كبيرة).
      expect(
        snake,
        equals(snake.toLowerCase()),
        reason: '${entry.key} → $snake: الاسم المستهدف يجب أن يكون snake_case',
      );
      // والمصدر camelCase (بلا شرطة سفلية) — عدا origin/version أحادية الكلمة.
      expect(
        entry.key.contains('_'),
        isFalse,
        reason:
            '${entry.key}: اسم حقل Dart/Appwrite يجب أن يكون camelCase بلا "_"',
      );
    }
  });

  test(
    'الرفع المباشر إلى D1 معطّل نهائياً — uploadData يرفع UnsupportedError '
    'قبل أي طلب HTTP',
    () async {
      final service = CloudflareD1Service(
        const CloudflareD1Config(
          accountId: 'a',
          databaseId: 'b',
          apiToken: 't',
        ),
      );
      // العقد: لا قراءة جداول ولا توليد SQL ولا طلبات شبكة — فشل فوري
      // (رفع متزامن قبل إرجاع Future، لذا نلتقطه عبر closure).
      expect(
        () => service.uploadData(tables: const []),
        throwsUnsupportedError,
      );
    },
  );

  test(
    'كل جدول مزامنة يحمل الأعمدة الـ 17 بصيغة snake_case (مسار مرآة D1)',
    () async {
      // kAppwriteSyncedTables هي نفسها الجداول المحددة افتراضياً في تبويب
      // Cloudflare D1 بالشاشة — تحقق أن المجموعة غير فارغة قبل الفحص.
      expect(kAppwriteSyncedTables, isNotEmpty);

      final failures = <String>[];
      for (final entity in kAppwriteSyncedTables) {
        // ✅ (تكييف Cloudflare) اسم الكيان قد يختلف عن الجدول المحلي:
        // blacklist → blacklist_entries (CloudflareConfig.entityToTable —
        // migration 73) بينما اسم جدول D1 يبقى blacklist.
        final localTable = CloudflareConfig.tableNameFor(entity) ?? entity;
        final columns = await tableColumns(localTable);

        for (final entry in kExpectedSyncFieldMapping.entries) {
          final dartField = entry.key;
          final expectedColumn = entry.value;
          if (!columns.contains(expectedColumn)) {
            failures.add(
              '$entity ($localTable): عمود "$expectedColumn" '
              '(من $dartField) غير موجود. '
              'الأعمدة الفعلية: ${columns.toList()..sort()}',
            );
          }
        }
      }

      expect(
        failures,
        isEmpty,
        reason:
            'خرائط حقول المزامنة مكسورة في ${failures.length} موضعاً — '
            'هذه الأعمدة هي ما يقرأه مسار المرآة حرفياً '
            '(SELECT * بلا تحويل):\n${failures.join('\n')}',
      );
    },
  );

  test(
    'لا يوجد عمود camelCase في جداول المزامنة (منع ازدواج الأعمدة في D1)',
    () async {
      final camelRegExp = RegExp('[A-Z]');
      final offenders = <String>[];

      for (final table in kAppwriteSyncedTables) {
        final columns = await tableColumns(table);
        for (final column in columns) {
          if (camelRegExp.hasMatch(column)) {
            offenders.add('$table.$column');
          }
        }
      }

      expect(
        offenders,
        isEmpty,
        reason:
            'أعمدة camelCase في القاعدة المحلية ستصل إلى D1 كما هي وتنشئ '
            'أعمدة موازية للأعمدة snake_case (ازدواجية بيانات '
            'عبر المصالحة): ${offenders.join('، ')}',
      );
    },
  );

  test(
    'القراءة بنمط SELECT * تُرجع أسماء snake_case (إدراج ثم قراءة كالمسار)',
    () async {
      // محاكاة المسار: الإدراج عبر drift ثم القراءة بنفس استعلام
      // المرآة (SELECT * FROM "table" LIMIT ? OFFSET ?) والتحقق أن مفاتيح
      // الخريطة هي أسماء snake_case الـ 17 نفسها.
      await db
          .into(db.rooms)
          .insert(
            RoomsCompanion.insert(
              localUuid: 'room-101-uuid',
              createdAt: 1735689600000,
              updatedAt: 1735776000000,
              lastModified: 1735776001000,
              roomNumber: '101',
              type: 'double',
              price: 100,
              status: 'شاغرة',
              serverId: const Value(7),
              createdAtIso: const Value('2026-01-01T00:00:00.000Z'),
              updatedAtIso: const Value('2026-01-02T00:00:00.000Z'),
              createdAtEpoch: const Value(1735689600),
              lastModifiedEpoch: const Value(1735776000),
              version: const Value(3),
              origin: const Value('local'),
              vectorClock: const Value('{"dev-a":1}'),
              deviceId: const Value('dev-a'),
              syncTimestamp: const Value(1735776001),
              idempotencyKey: const Value('idem-key-1'),
            ),
          );

      // نفس قراءة المسار: SELECT * — مفاتيح r.data هي ما يصل D1 حرفياً.
      final rows = await db.customSelect('SELECT * FROM "rooms"').get();
      expect(rows, hasLength(1));
      final uploaded = rows.first.data;

      for (final entry in kExpectedSyncFieldMapping.entries) {
        expect(
          uploaded.containsKey(entry.value),
          isTrue,
          reason:
              'الصف المقروء لا يحتوي عمود "${entry.value}" (المتوقع من '
              '${entry.key}) — المفاتيح الفعلية: ${uploaded.keys.toList()..sort()}',
        );
      }
      // عينة قيم للتأكد من أن الأعمدة ليست موجودة فحسب بل تحمل بياناتنا.
      expect(uploaded['local_uuid'], 'room-101-uuid');
      expect(uploaded['server_id'], 7);
      expect(uploaded['last_modified'], 1735776001000);
      expect(uploaded['created_at_iso'], '2026-01-01T00:00:00.000Z');
      expect(uploaded['updated_at_iso'], '2026-01-02T00:00:00.000Z');
      expect(uploaded['created_at_epoch'], 1735689600);
      expect(uploaded['last_modified_epoch'], 1735776000);
      expect(uploaded['sync_timestamp'], 1735776001);
      expect(uploaded['vector_clock'], '{"dev-a":1}');
      expect(uploaded['device_id'], 'dev-a');
      expect(uploaded['origin'], 'local');
      expect(uploaded['version'], 3);
      expect(uploaded['idempotency_key'], 'idem-key-1');
    },
  );

  test(
    'الفجوة F1: صفوف blacklist (created_by) مستبعدة من قراءة shift_notes '
    'المفلترة في العدّ والقراءة — مع بقاءها محلياً',
    () async {
      // ملاحظة عادية createdBy='user' (الافتراضي).
      await db
          .into(db.shiftNotes)
          .insert(
            ShiftNotesCompanion.insert(
              localUuid: 'note-user-1',
              createdAt: 1735689600000,
              updatedAt: 1735689600000,
              lastModified: 1735689600000,
              title: 'ملاحظة نوبة',
              content: 'محتوى عادي',
            ),
          );

      // صف قائمة سوداء — كما تكتبه `_syncBlacklist` حرفياً.
      await db
          .into(db.shiftNotes)
          .insert(
            ShiftNotesCompanion.insert(
              localUuid: 'bl-uuid-1',
              createdAt: 1735689600000,
              updatedAt: 1735689600001,
              lastModified: 1735689600001,
              title: 'ضيف محظور',
              content: '{"nationalId":"N1","reason":"تهريب"}',
              createdBy: const Value('blacklist'),
            ),
          );

      // نفس بناء المرآة: العدّ مُفلتر + القراءة مُفلترة.
      final countRows = await db
          .customSelect(
            'SELECT COUNT(*) AS n FROM "shift_notes" '
            'WHERE $kShiftNotesD1ExclusionWhere',
          )
          .get();
      final count = countRows.first.data['n'] as int;
      expect(count, 1, reason: 'العدّ يجب أن يستبعد صف blacklist');

      final rows = await db
          .customSelect(
            'SELECT * FROM "shift_notes" WHERE $kShiftNotesD1ExclusionWhere '
            'LIMIT ? OFFSET ?',
            variables: [Variable.withInt(100), Variable.withInt(0)],
          )
          .get();
      expect(rows, hasLength(1));
      expect(rows.first.data['local_uuid'], 'note-user-1');
      // هوية صف blacklist ومحتواه لا يظهران في نتيجة القراءة المفلترة.
      final blob = jsonEncode(rows.map((r) => r.data).toList());
      expect(blob, isNot(contains('bl-uuid-1')));
      expect(blob, isNot(contains('تهريب')));

      // والاستبعاد عرضي — البيانات تبقى محلياً وسليمة.
      final localAll = await db.select(db.shiftNotes).get();
      expect(localAll, hasLength(2));
      expect(
        localAll
            .where((r) => r.createdBy == 'blacklist')
            .map((r) => r.localUuid),
        ['bl-uuid-1'],
      );
    },
  );

  test('ثوابت الفجوات F1/F2: الفلتر الصحيح والجدول التركيبي مُعرّفان', () {
    // الفلتر يسمح بـ NULL ويستبعد 'blacklist' حرفياً.
    expect(kShiftNotesD1ExclusionWhere, contains('created_by IS NULL'));
    expect(kShiftNotesD1ExclusionWhere, contains("created_by <> 'blacklist'"));
    // ✅ تحديث (2026-10-11) لمعمارية migration 72:
    // - app_users لم يعد يُرفع إلى D1 إطلاقاً (متزامن عبر Appwrite outbox مباشرة)
    //   → لا جداول تركيبية في مسار D1 بعد الآن.
    // - blacklist صار جدول Drift حقيقي ضمن الجداول المتزامنة (بلا صفوف تركيبية).
    expect(
      kD1SyntheticTables,
      isEmpty,
      reason: 'لا مصادر تركيبية بعد إزالة app_users من مسار D1',
    );
    expect(kAppwriteSyncedTables, isNot(contains('app_users')));
    expect(
      kAppwriteSyncedTables,
      contains('blacklist'),
      reason: 'blacklist جدول متزامن حقيقي منذ migration 72',
    );
  });

  test('الفجوة F2: بناء صفوف app_users التركيبية — الدمج والأمان والثبات', () {
    const localHash = r'pbkdf2_sha256$100000$localSalt$localHash==';
    const cloudHash = r'pbkdf2_sha256$100000$cloudSalt$cloudHash==';
    final rows = buildAppUsersBackupRows(
      const AppUsersBackupInputs(
        localAccounts: {
          'yasser': {
            'password': localHash,
            'full_name': 'ياسر',
            'user_type': 'employee',
            'id': 2,
          },
          'محلي_فقط': {
            'password': localHash,
            'full_name': 'حساب لم يُرفع بعد',
            'user_type': 'employee',
            'id': 3,
          },
        },
        cloudAccounts: {
          'yasser': {
            'password': cloudHash,
            'full_name': 'ياسر (سحابي)',
            'user_type': 'manager',
            'role': 'manager',
            'permissions_json': '["bookings","payments"]',
            'active': false,
            'is_locked': true,
            'credentials_version': 4,
            'version': 7,
            'lastModified': 1234567,
            'doc_id': 'user_abc123',
            'cloud_user_id': 'user_abc123',
            'is_cloud': true,
          },
        },
        permissionsByUser: {
          'yasser': ['dashboard', 'rooms'],
          'admin': ['all'],
        },
        fixedAccounts: {
          'admin': {
            // كلمة مرور كودية — يجب ألا تصل المرآة بأي صيغة.
            'password': 'plain-secret-never-export',
            'user_type': 'admin',
            'full_name': 'مدير النظام',
            'id': 1,
          },
        },
        exportedAtIso: '2026-10-04T00:00:00.000Z',
      ),
    );

    // admin + yasser (مُدمج) + محلي_فقط + (لا يوجد حساب سحابي آخر هنا).
    expect(rows, hasLength(3));
    // ترتيب مستقر بالاسم.
    expect(rows.map((r) => r['username']).toList(), [
      'admin',
      'yasser',
      'محلي_فقط',
    ]);
    // الأعمدة بترتيبها الثابت حرفياً.
    expect(rows.first.keys.toList(), kAppUsersD1Columns);

    // 1) الحساب الثابت: بلا تجزئة كلمة مرور إطلاقاً.
    final admin = rows.first;
    expect(admin['username'], 'admin');
    expect(admin['doc_id'], 'local_admin');
    expect(
      admin['password_hash'],
      isNull,
      reason: 'بيانات اعتماد الحسابات الكودية لا تُصدَّر',
    );
    expect(admin['permissions'], '["all"]');
    expect(admin['is_cloud'], 0);
    expect(admin['user_type'], 'admin');

    // 2) السحابة تغلب المحلي بنفس اسم المستخدم.
    final yasser = rows.firstWhere((r) => r['username'] == 'yasser');
    expect(yasser['doc_id'], 'user_abc123');
    expect(yasser['password_hash'], cloudHash);
    expect(yasser['is_cloud'], 1);
    expect(yasser['active'], 0);
    expect(yasser['is_locked'], 1);
    expect(yasser['permissions'], '["bookings","payments"]');
    expect(yasser['credentials_version'], 4);
    expect(yasser['version'], 7);
    expect(yasser['last_modified'], 1234567);
    expect(yasser['user_type'], 'manager');
    expect(yasser['role'], 'manager');

    // 3) الحساب المحلي الصرف: تجزئة محلية + صلاحيات من الخريطة.
    final localOnly = rows.last;
    expect(localOnly['doc_id'], 'local_محلي_فقط');
    expect(localOnly['password_hash'], localHash);
    expect(localOnly['is_cloud'], 0);
    expect(
      localOnly['permissions'],
      '[]',
      reason: 'بلا صلاحيات في الخريطة → مصفوفة فارغة JSON',
    );

    // 4) الأمان: لا نص صريح لأي كلمة مرور في الصفوف كله.
    final blob = jsonEncode(rows);
    expect(blob, isNot(contains('plain-secret-never-export')));
    // والتجزئات فقط تظهر.
    expect(blob, contains(cloudHash));
    expect(blob, contains(localHash));
  });

  test('sliceRows يطابق دلالات LIMIT/OFFSET المستخدمة في readChunk', () {
    final rows = List<Map<String, Object?>>.generate(5, (i) => {'i': i});
    expect(sliceRows(rows, 2, 0).map((r) => r['i']), [0, 1]);
    expect(sliceRows(rows, 2, 2).map((r) => r['i']), [2, 3]);
    expect(sliceRows(rows, 2, 4).map((r) => r['i']), [4]);
    expect(sliceRows(rows, 10, 0), hasLength(5));
    expect(sliceRows(rows, 2, 5), isEmpty, reason: 'OFFSET بعد النهاية');
    expect(sliceRows(rows, 0, 0), isEmpty, reason: 'LIMIT=0 آمن');
  });
}
