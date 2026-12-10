// اختبارات خدمة النسخ الاحتياطي المحلي (local_backup_service.dart)
// بقاعدة بيانات ملفات حقيقية داخل مجلد مؤقت: إنشاء نسخ JSON وSQLite،
// سرد النسخ مع بياناتها الوصفية، الاستعادة، ثم الحذف.
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' as d;
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as sqflite_ffi;

import 'package:marina_hotel_mobile/services/google_drive_backup_service.dart';
import 'package:marina_hotel_mobile/services/local_backup_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';

class _TempPathProvider extends PathProviderPlatform {
  final String root;
  _TempPathProvider(this.root);

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late PathProviderPlatform originalPlatform;

  Future<Room> seedRoom(String number) async {
    final db = DatabaseManager.instance;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    await db
        .into(db.rooms)
        .insert(
          RoomsCompanion.insert(
            localUuid: 'lb-test-$number',
            createdAt: nowMs,
            updatedAt: nowMs,
            lastModified: nowMs,
            roomNumber: number,
            type: 'double',
            price: 15000,
            status: 'available',
          ),
        );
    return (db.select(
      db.rooms,
    )..where((t) => t.roomNumber.equals(number))).getSingle();
  }

  Future<void> seedBooking(String localUuid, String roomNumber) async {
    final db = DatabaseManager.instance;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    await db
        .into(db.bookings)
        .insert(
          BookingsCompanion.insert(
            localUuid: localUuid,
            createdAt: nowMs,
            updatedAt: nowMs,
            lastModified: nowMs,
            guestName: 'ضيف النسخ',
            guestPhone: '777123456',
            guestNationality: 'يمني',
            checkinDate: '2026-12-01',
            checkoutDate: const d.Value('2026-12-05'),
            status: 'active',
            roomNumber: roomNumber,
          ),
        );
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('local_backup_test_');
    originalPlatform = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TempPathProvider(tempDir.path);
    SharedPreferences.setMockInitialValues(<String, Object>{
      'appwrite_sync_enabled': false,
      'auto_backup_enabled': false,
    });
    // نفس تهيئة main() على سطح المكتب: مصنع FFI + مسار قواعد البيانات
    // في المجلد المؤقت حتى يجد getDatabasesPath ملف marina_hotel.db.
    sqflite_ffi.sqfliteFfiInit();
    sqflite_ffi.databaseFactory = sqflite_ffi.databaseFactoryFfi;
    await sqflite_ffi.databaseFactoryFfi.setDatabasesPath(tempDir.path);
    // فتح قاعدة الملفات الحقيقية داخل المجلد المؤقت.
    // reopen() يضبط العلم _isRestoring=false بعد أن يتركه close()
    // في tearDown السابق صائباً (سلوك حراسة الاستعادة في التطبيق).
    await DatabaseManager.reopen();
  });

  tearDown(() async {
    await DatabaseManager.close();
    PathProviderPlatform.instance = originalPlatform;
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('المجلد والأذونات', () {
    test('checkPermissions تنجح على منصات الاختبار', () async {
      final svc = LocalBackupService();
      expect(await svc.checkPermissions(), isTrue);
    });

    test(
      'getBackupDirectory ينشئ مجلد MarinaHotelBackups ويحفظ مساره',
      () async {
        final svc = LocalBackupService();
        final dir = await svc.getBackupDirectory();
        expect(dir.existsSync(), isTrue);
        expect(
          dir.path,
          tempDir.path,
          reason: 'على سطح المكتب يكون مجلد النسخ هو مجلد المستندات نفسه',
        );
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('local_backup_path'), dir.path);
        // الاستدعاء الثاني يعيد نفس المجلد المخزّن.
        final again = await svc.getBackupDirectory();
        expect(again.path, dir.path);
      },
    );
  });

  group('نسخة JSON كاملة الدورة', () {
    test(
      'createLocalBackup(json) يكتب ملفاً وبيانات وصفية ويحدّث التفضيلات',
      () async {
        final svc = LocalBackupService();
        await seedRoom('101');
        await seedBooking('bk-1', '101');

        final path = await svc.createLocalBackup(format: BackupFormat.json);
        expect(File(path).existsSync(), isTrue);
        expect(
          path,
          endsWith('.json.gz'),
          reason: 'النسخ JSON تُكتب مضغوطة بـ gzip',
        );

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('last_local_backup_timestamp'), isNotNull);
        // نسخ JSON تحتوي بياناتها الوصفية داخل الملف المضغوط نفسه
        // (لا ملف وصفية منفصل كنسخ SQLite).
        final content = GZipCodec().decode(await File(path).readAsBytes());
        final backupMap =
            jsonDecode(utf8.decode(content)) as Map<String, dynamic>;
        expect(backupMap['metadata'], isNotNull);
        expect(backupMap['rooms'], isA<List<dynamic>>());
      },
    );

    test('listLocalBackups يعرف النسخة الجديدة مع عدد السجلات', () async {
      final svc = LocalBackupService();
      await seedRoom('102');
      final path = await svc.createLocalBackup(format: BackupFormat.json);

      final backups = await svc.listLocalBackups();
      final found = backups.where((b) => b.filePath == path).toList();
      expect(found, hasLength(1));
      expect(found.single.format, BackupFormat.json);
      expect(found.single.sizeBytes, greaterThan(0));
      expect(found.single.metadata, isNotNull);
      expect(found.single.metadata!.totalRecords, greaterThan(0));
      expect(found.single.createdTime, isNotNull);
    });

    test('deleteLocalBackup يحذف الملف وملف الوصف من القائمة', () async {
      final svc = LocalBackupService();
      final path = await svc.createLocalBackup(format: BackupFormat.json);
      expect(
        (await svc.listLocalBackups()).where((b) => b.filePath == path),
        hasLength(1),
      );

      await svc.deleteLocalBackup(path);
      expect(File(path).existsSync(), isFalse);
      expect(
        (await svc.listLocalBackups()).where((b) => b.filePath == path),
        isEmpty,
      );
    });
  });

  group('نسخة SQLite كاملة الدورة', () {
    test(
      'createLocalBackup(sqlite) ينسخ ملف قاعدة البيانات ويتحقق من سلامته',
      () async {
        final svc = LocalBackupService();
        await seedRoom('201');
        final path = await svc.createLocalBackup(format: BackupFormat.sqlite);

        expect(path, endsWith('.db'));
        final f = File(path);
        expect(f.existsSync(), isTrue);
        expect(
          f.lengthSync(),
          greaterThan(4096),
          reason: 'نسخة قاعدة بيانات حقيقية يجب أن تتجاوز حجم رأس SQLite',
        );

        final backups = await svc.listLocalBackups();
        expect(backups.where((b) => b.filePath == path), hasLength(1));
        expect(
          backups.firstWhere((b) => b.filePath == path).format,
          BackupFormat.sqlite,
        );
      },
    );

    test('restoreFromLocalBackup يرفض استبدال قاعدة SQLite الحية', () async {
      final svc = LocalBackupService();
      await seedRoom('301');
      final path = await svc.createLocalBackup(format: BackupFormat.sqlite);

      await expectLater(
        svc.restoreFromLocalBackup(path),
        throwsUnsupportedError,
      );
      final db = DatabaseManager.instance;
      final restored = await (db.select(
        db.rooms,
      )..where((t) => t.roomNumber.equals('301'))).get();
      expect(restored, hasLength(1));
    });
  });

  group('الاستعادة من JSON', () {
    test(
      'restoreFromLocalBackup(json) يعيد الصفوف بعد تفريغ الجداول',
      () async {
        final svc = LocalBackupService();
        await seedRoom('401');
        await seedRoom('402');
        final path = await svc.createLocalBackup(format: BackupFormat.json);

        final db = DatabaseManager.instance;
        await (db.delete(
          db.rooms,
        )..where((t) => t.roomNumber.isIn(['401', '402']))).go();
        final afterDelete = await db.select(db.rooms).get();
        expect(afterDelete, isEmpty);

        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt('cf_last_pull_cursor', 321);
        await prefs.setBool('cf_full_sync_completed', true);
        await svc.restoreFromLocalBackup(path);
        expect(prefs.getInt('cf_last_pull_cursor'), 0);
        expect(prefs.getBool('cf_full_sync_completed'), isFalse);
        expect(prefs.getBool('cf_restore_replay_pending'), isTrue);
        final restored = await (db.select(
          db.rooms,
        )..where((t) => t.roomNumber.isIn(['401', '402']))).get();
        expect(
          restored,
          hasLength(2),
          reason: 'الاستعادة JSON يجب أن تعيد الغرفتين المحذوفتين',
        );
      },
    );

    test(
      'فشل الاستعادة لا يغيّر تفضيلات المزامنة ولا البيانات القديمة',
      () async {
        final svc = LocalBackupService();
        await seedRoom('501');
        final path = await svc.createLocalBackup(format: BackupFormat.json);
        final backup =
            jsonDecode(
                  utf8.decode(
                    GZipCodec().decode(await File(path).readAsBytes()),
                  ),
                )
                as Map<String, dynamic>;
        // صف غير صالح يجعل الإدراج يفشل بعد أن تكون الغرف قد أُدرجت داخل
        // transaction، بما يختبر التراجع الكامل عن قاعدة البيانات.
        backup['payments'] = [
          {
            'localUuid': 'invalid-payment',
            'createdAt': {'invalid': true},
            'amount': 100,
            'paymentDate': '2026-12-01',
          },
        ];
        final metadata = Map<String, dynamic>.from(backup['metadata'] as Map);
        metadata['data_hash'] = GoogleDriveBackupService.computeBackupChecksum(
          backup,
        );
        backup['metadata'] = metadata;
        await File(
          path,
        ).writeAsBytes(GZipCodec().encode(utf8.encode(jsonEncode(backup))));

        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt('cf_last_pull_cursor', 123);
        await prefs.setBool('cf_full_sync_completed', true);
        await prefs.setBool('cf_timestamp_normalization_v1_done', true);
        await prefs.setBool('cf_restore_replay_pending', false);
        await prefs.setString('cf_sync_stats_v1', 'keep-me');

        await expectLater(svc.restoreFromLocalBackup(path), throwsA(anything));
        final db = DatabaseManager.instance;
        expect(
          await (db.select(
            db.rooms,
          )..where((t) => t.roomNumber.equals('501'))).get(),
          hasLength(1),
        );
        expect(prefs.getInt('cf_last_pull_cursor'), 123);
        expect(prefs.getBool('cf_full_sync_completed'), isTrue);
        expect(prefs.getBool('cf_timestamp_normalization_v1_done'), isTrue);
        expect(prefs.getBool('cf_restore_replay_pending'), isFalse);
        expect(prefs.getString('cf_sync_stats_v1'), 'keep-me');
      },
    );
  });

  group('حالة عدم وجود نسخ', () {
    test('listLocalBackups في مجلد فارغ يعيد قائمة فارغة', () async {
      final svc = LocalBackupService();
      expect(await svc.listLocalBackups(), isEmpty);
    });
  });
}
