// اختبارات بلا شبكة لخدمات النسخ الاحتياطي:
// GoogleDriveBackupService (تصدير القاعدة إلى JSON كامل، تقدير الحجم،
// إعدادات النسخ التلقائي في التفضيلات) وSmartSyncManager (تهيئة آمنة
// بلا تسجيل دخول). قاعدة ملفات حقيقية داخل مجلد مؤقت.
import 'dart:io';

import 'package:drift/drift.dart' as d;
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:marina_hotel_mobile/services/google_drive_backup_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/smart_sync_manager.dart';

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

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('backup_offline_test_');
    originalPlatform = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TempPathProvider(tempDir.path);
    SharedPreferences.setMockInitialValues(<String, Object>{
      'appwrite_sync_enabled': false,
      'auto_backup_enabled': false,
      'smart_sync_enabled': false,
    });
    await DatabaseManager.reopen();
    // مزروعة أساسية لضمان أن التصدير يحمل صفوفاً فعلية.
    final db = DatabaseManager.instance;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    await db
        .into(db.rooms)
        .insert(
          RoomsCompanion.insert(
            localUuid: 'bo-room-701',
            createdAt: nowMs,
            updatedAt: nowMs,
            lastModified: nowMs,
            roomNumber: '701',
            type: 'double',
            price: 15000,
            status: 'available',
          ),
        );
    await db
        .into(db.bookings)
        .insert(
          BookingsCompanion.insert(
            localUuid: 'bo-booking-1',
            createdAt: nowMs,
            updatedAt: nowMs,
            lastModified: nowMs,
            roomNumber: '701',
            guestName: 'ضيف التصدير',
            guestPhone: '777123456',
            guestNationality: 'يمني',
            checkinDate: '2026-12-01',
            checkoutDate: const d.Value('2026-12-05'),
            status: 'active',
          ),
        );
  });

  tearDown(() async {
    await DatabaseManager.close();
    PathProviderPlatform.instance = originalPlatform;
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('GoogleDriveBackupService — التصدير بلا شبكة', () {
    test('exportDatabaseToJson يصدّر كل الجداول مع الصفوف المزروعة', () async {
      final svc = GoogleDriveBackupService();
      final data = await svc.exportDatabaseToJson();

      expect(
        data['metadata'],
        isNotNull,
        reason: 'خريطة النسخة تحتوي البيانات الوصفية',
      );
      expect(data['rooms'], isA<List<dynamic>>());
      expect(data['rooms'] as List<dynamic>, hasLength(1));
      expect(data['bookings'], isA<List<dynamic>>());
      expect(data['bookings'] as List<dynamic>, hasLength(1));
      // جدول تعديلات أسعار الحجز يجب أن يظهر في التصدير حتى لو فارغاً —
      // (هو نفسه الجدول الذي كان يُسقط من رفع D1 سابقاً).
      expect(data.containsKey('booking_price_adjustments'), isTrue);
      expect(data.containsKey('booking_nights'), isTrue);
      expect(data.containsKey('guest_infos'), isTrue);
      expect(data.containsKey('expenses'), isTrue);
      expect(data.containsKey('payments'), isTrue);
      expect(data.containsKey('debts'), isTrue);
    });

    test('exportDatabaseToJson يتكرر بنتيجة مستقرة (حتمية)', () async {
      final svc = GoogleDriveBackupService();
      final first = await svc.exportDatabaseToJson();
      final second = await svc.exportDatabaseToJson();
      expect(
        second['rooms'] as List<dynamic>,
        hasLength((first['rooms'] as List<dynamic>).length),
      );
    });

    test('estimateDatabaseSize يعيد حجماً موجباً معقولاً', () async {
      final svc = GoogleDriveBackupService();
      final size = await svc.estimateDatabaseSize();
      expect(size, greaterThan(0));
      expect(
        size,
        lessThan(10 * 1024 * 1024),
        reason: 'قاعدة اختبار صغيرة يجب ألا يتجاوز تصديرها 10MB',
      );
    });
  });

  group('GoogleDriveBackupService — إعدادات النسخ التلقائي', () {
    test(
      'isAutoBackupEnabled يضبط القيمة الافتراضية true عند الغياب',
      () async {
        // تفضيلات نظيفة بلا المفتاح لتغطية مسار القيمة الافتراضية.
        SharedPreferences.setMockInitialValues(<String, Object>{});
        final svc = GoogleDriveBackupService();
        expect(await svc.isAutoBackupEnabled(), isTrue);
      },
    );

    test(
      'setAutoBackupEnabled(false) يُلغي الجدولة وتعود القراءة false',
      () async {
        final svc = GoogleDriveBackupService();
        await svc.setAutoBackupEnabled(false);
        expect(await svc.isAutoBackupEnabled(), isFalse);
      },
    );

    test('تكرار النسخ الاحتياطي الافتراضية وقراءتها بعد التعديل', () async {
      final svc = GoogleDriveBackupService();
      expect(await svc.getAutoBackupFrequency(), 'daily');
      await svc.setAutoBackupFrequency('weekly');
      expect(await svc.getAutoBackupFrequency(), 'weekly');

      expect(await svc.getAutoBackupTime(), '02:00');
      await svc.setAutoBackupTime('03:30');
      expect(await svc.getAutoBackupTime(), '03:30');
    });

    test('getLastBackupTime بدون سجل يرد null', () async {
      final svc = GoogleDriveBackupService();
      expect(await svc.getLastBackupTime(), isNull);
    });
  });

  group('SmartSyncManager — تهيئة بلا تسجيل دخول', () {
    test('initialize يكتمل ويبقي isDriveSignedIn=false', () async {
      final manager = SmartSyncManager.instance;
      await manager.initialize(GoogleDriveBackupService());
      expect(manager.isDriveSignedIn, isFalse);
    });

    test('onGoogleDriveSignInChanged(false) يكتمل بلا أثر', () async {
      final manager = SmartSyncManager.instance;
      await manager.initialize(GoogleDriveBackupService());
      // مسار العودة المبكر: لا مزامنة عند عدم تسجيل الدخول.
      await manager.onGoogleDriveSignInChanged(false);
      expect(manager.isDriveSignedIn, isFalse);
    });
  });
}
