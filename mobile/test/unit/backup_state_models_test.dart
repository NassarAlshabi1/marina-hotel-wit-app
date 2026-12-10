// اختبارات وحدة لحالات النسخ الاحتياطي الصرفة في lib/providers/backup_provider.dart:
// تعدادَي BackupStatus وBackupType، وAutoBackupSettings (القيم الافتراضية
// وcopyWith لكل حقل)، وBackupState (المنشئ وcopyWith وgetter الحالة).
//
// هذه فئات نقيّة بلا قاعدة بيانات أو مزودات أو شبكة — لا تحتاج تهيئة
// SharedPreferences (التكوين العام في flutter_test_config.dart يكفي).
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in/google_sign_in.dart';

import 'package:marina_hotel_mobile/providers/backup_provider.dart';
import 'package:marina_hotel_mobile/services/local_backup_service.dart'
    show LocalBackupFile;

/// حساب Google وهمي — GoogleSignInAccount بلا مُنشئ عام، والمؤشر على
/// الكائن هو كل ما تحتاجه BackupState (isSignedIn تعتمد على != null فقط).
class _FakeGoogleAccount implements GoogleSignInAccount {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

AutoBackupSettings _customSettings() {
  return const AutoBackupSettings(
    isEnabled: false,
    frequency: 'weekly',
    time: '03:45',
    weekday: 3,
    day: 5,
    backupType: BackupType.googleDrive,
    enableLocalBackup: false,
    enableGoogleDriveBackup: true,
    backupFormat: BackupFormat.json,
  );
}

void main() {
  group('BackupStatus', () {
    test('يحتوي تسع حالات بالترتيب المتوقع', () {
      expect(BackupStatus.values.length, 9);
      expect(BackupStatus.values[0], BackupStatus.idle);
      expect(BackupStatus.values[1], BackupStatus.signIn);
      expect(BackupStatus.values[2], BackupStatus.uploading);
      expect(BackupStatus.values[3], BackupStatus.downloading);
      expect(BackupStatus.values[4], BackupStatus.restoring);
      expect(BackupStatus.values[5], BackupStatus.success);
      expect(BackupStatus.values[6], BackupStatus.error);
      expect(BackupStatus.values[7], BackupStatus.checkingPermissions);
      expect(BackupStatus.values[8], BackupStatus.importingFile);
    });

    test('أسماء القيم هي المعرّفات Dart (تُخزن في السجلات كما هي)', () {
      expect(BackupStatus.idle.name, 'idle');
      expect(BackupStatus.signIn.name, 'signIn');
      expect(BackupStatus.uploading.name, 'uploading');
      expect(BackupStatus.restoring.name, 'restoring');
      expect(BackupStatus.error.name, 'error');
      expect(BackupStatus.importingFile.name, 'importingFile');
    });
  });

  group('BackupType', () {
    test('يحتوي ثلاثة أنواع: Drive ومحلي وكليهما', () {
      expect(BackupType.values.length, 3);
      expect(BackupType.googleDrive, isNot(BackupType.local));
      expect(BackupType.local, isNot(BackupType.both));
      expect(BackupType.both, isNot(BackupType.googleDrive));
    });
  });

  group('AutoBackupSettings', () {
    test('القيم الافتراضية: مفعّل يومياً 02:00 بكلا النوعين بصيغة SQLite', () {
      const s = AutoBackupSettings();
      expect(s.isEnabled, isTrue);
      expect(s.frequency, 'daily');
      expect(s.time, '02:00');
      expect(s.weekday, isNull);
      expect(s.day, isNull);
      expect(s.backupType, BackupType.both);
      expect(s.enableLocalBackup, isTrue);
      expect(s.enableGoogleDriveBackup, isTrue);
      // ✅ إصلاح 2026-06-28: الافتراضي SQLite .db بدلاً من JSON
      expect(s.backupFormat, BackupFormat.sqlite);
    });

    test('copyWith يستبدل كل حقل ممرر فقط', () {
      const base = AutoBackupSettings();
      final s = base.copyWith(
        isEnabled: false,
        frequency: 'monthly',
        time: '23:59',
        weekday: 1,
        day: 31,
        backupType: BackupType.local,
        enableLocalBackup: false,
        enableGoogleDriveBackup: false,
        backupFormat: BackupFormat.json,
      );

      expect(s.isEnabled, isFalse);
      expect(s.frequency, 'monthly');
      expect(s.time, '23:59');
      expect(s.weekday, 1);
      expect(s.day, 31);
      expect(s.backupType, BackupType.local);
      expect(s.enableLocalBackup, isFalse);
      expect(s.enableGoogleDriveBackup, isFalse);
      expect(s.backupFormat, BackupFormat.json);

      // الأصل لم يتغير (فئات ثابتة السلوك عبر حقول نهائية)
      expect(base.frequency, 'daily');
      expect(base.backupType, BackupType.both);
    });

    test('copyWith بلا وسائط يحافظ على كل القيم المخصصة', () {
      final custom = _customSettings();
      final s = custom.copyWith();

      expect(s.isEnabled, isFalse);
      expect(s.frequency, 'weekly');
      expect(s.time, '03:45');
      expect(s.weekday, 3);
      expect(s.day, 5);
      expect(s.backupType, BackupType.googleDrive);
      expect(s.enableLocalBackup, isFalse);
      expect(s.enableGoogleDriveBackup, isTrue);
      expect(s.backupFormat, BackupFormat.json);
    });

    test('copyWith جزئي يحافظ على القيم غير الممررة', () {
      final custom = _customSettings();
      final s = custom.copyWith(time: '05:00', weekday: 6);

      expect(s.time, '05:00');
      expect(s.weekday, 6);
      // الباقي من الإعدادات المخصصة
      expect(s.isEnabled, isFalse);
      expect(s.frequency, 'weekly');
      expect(s.day, 5);
      expect(s.backupType, BackupType.googleDrive);
      expect(s.enableLocalBackup, isFalse);
      expect(s.enableGoogleDriveBackup, isTrue);
      expect(s.backupFormat, BackupFormat.json);
    });

    test('تعديل النوع الوحيد لا يمس صيغة النسخ الاحتياطي', () {
      const s0 = AutoBackupSettings();
      final s1 = s0.copyWith(backupType: BackupType.googleDrive);
      expect(s1.backupType, BackupType.googleDrive);
      expect(s1.backupFormat, BackupFormat.sqlite);
      expect(s1.enableLocalBackup, isTrue);
    });
  });

  group('BackupState', () {
    test('القيم الافتراضية للمنشئ', () {
      final state = BackupState();

      expect(state.status, BackupStatus.idle);
      expect(state.message, isNull);
      expect(state.progress, isNull);
      expect(state.signedInAccount, isNull);
      expect(state.lastBackupTime, isNull);
      expect(state.availableBackups, isEmpty);
      expect(state.localBackups, isEmpty);
      expect(state.lastLocalBackupTime, isNull);
      expect(state.autoSettings.isEnabled, isTrue);
      expect(state.autoSettings.frequency, 'daily');
      expect(state.autoSettings.backupFormat, BackupFormat.sqlite);
      expect(state.databaseSizeBytes, isNull);
      expect(state.hasStoragePermission, isFalse);
      expect(state.backupFolderInfo, isNull);
      expect(state.lastSqliteBackupPath, isNull);
      expect(state.driveLoginSkipped, isFalse);
      expect(state.googleDriveSyncEnabled, isFalse);
      expect(state.restartRequired, isFalse);
    });

    test('copyWith يستبدل الحقول الممررة ويحافظ على الباقي', () {
      final account = _FakeGoogleAccount();
      final now = DateTime(2026, 12, 7, 10, 0);
      final state = BackupState(
        status: BackupStatus.uploading,
        message: 'جاري الرفع',
        progress: 0.25,
        signedInAccount: account,
        lastBackupTime: now,
        lastLocalBackupTime: now,
        databaseSizeBytes: 1024,
        hasStoragePermission: true,
        backupFolderInfo: <String, dynamic>{'path': '/tmp/backup'},
        lastSqliteBackupPath: '/tmp/backup/marina.db',
        driveLoginSkipped: true,
        googleDriveSyncEnabled: true,
      );

      final updated = state.copyWith(
        status: BackupStatus.downloading,
        message: 'جاري التنزيل',
        progress: 0.75,
      );

      // المستبدل
      expect(updated.status, BackupStatus.downloading);
      expect(updated.message, 'جاري التنزيل');
      expect(updated.progress, 0.75);
      // المحفوظ من الحالة الأصلية
      expect(updated.signedInAccount, same(account));
      expect(updated.lastBackupTime, now);
      expect(updated.lastLocalBackupTime, now);
      expect(updated.databaseSizeBytes, 1024);
      expect(updated.hasStoragePermission, isTrue);
      expect(updated.backupFolderInfo, <String, dynamic>{
        'path': '/tmp/backup',
      });
      expect(updated.lastSqliteBackupPath, '/tmp/backup/marina.db');
      expect(updated.driveLoginSkipped, isTrue);
      expect(updated.googleDriveSyncEnabled, isTrue);
    });

    test('قوائم النسخ الاحتياطية تُستبدل في copyWith ولا تُشارك مع الأصل', () {
      final original = BackupState();
      final driveFile = DriveBackupFile(
        fileId: 'f-1',
        fileName: 'marina-2026.db',
        createdTime: DateTime(2026, 12, 1),
        size: 4096,
      );
      final localFile = LocalBackupFile(
        fileName: 'local-2026.db',
        filePath: '/tmp/local-2026.db',
        createdTime: DateTime(2026, 12, 2),
        sizeBytes: 8192,
        format: BackupFormat.sqlite,
      );

      final withLists = original.copyWith(
        availableBackups: <DriveBackupFile>[driveFile],
        localBackups: <LocalBackupFile>[localFile],
      );

      expect(withLists.availableBackups, hasLength(1));
      expect(withLists.availableBackups.first.fileId, 'f-1');
      expect(withLists.localBackups, hasLength(1));
      expect(withLists.localBackups.first.format, BackupFormat.sqlite);
      // الأصل بقي فارغاً
      expect(original.availableBackups, isEmpty);
      expect(original.localBackups, isEmpty);

      // التحديث اللاحق بلا قوائم يحافظ على القوائم الحالية
      final after = withLists.copyWith(status: BackupStatus.success);
      expect(after.availableBackups, hasLength(1));
      expect(after.localBackups, hasLength(1));
    });

    test('copyWith مخصص للإعدادات التلقائية يستبدل autoSettings فقط', () {
      const custom = AutoBackupSettings(frequency: 'weekly', time: '04:00');
      final state = BackupState(status: BackupStatus.idle);
      final updated = state.copyWith(autoSettings: custom);

      expect(updated.autoSettings.frequency, 'weekly');
      expect(updated.autoSettings.time, '04:00');
      expect(updated.status, BackupStatus.idle);
    });

    test('restartRequired يُمسح بأي تحديث لاحق (سلوك موثّق)', () {
      final restored = BackupState(
        status: BackupStatus.restoring,
        restartRequired: true,
      );
      expect(restored.restartRequired, isTrue);

      // أي copyWith بلا العلم يُعيد تعيينه إلى false
      final later = restored.copyWith(message: 'تمت الاستعادة');
      expect(later.restartRequired, isFalse);

      // ويُعاد تعيينه حتى مع تحديث حقل آخر صريح
      expect(
        restored.copyWith(status: BackupStatus.idle).restartRequired,
        isFalse,
      );
      // وتعيينه صراحة يُبقيه
      expect(
        restored
            .copyWith(status: BackupStatus.success, restartRequired: true)
            .restartRequired,
        isTrue,
      );
    });

    test('isSignedIn تعتمد على وجود الحساب فقط', () {
      expect(BackupState().isSignedIn, isFalse);
      expect(
        BackupState(driveLoginSkipped: true).isSignedIn,
        isFalse, // العلم لا يصنع دخولاً
      );
      expect(
        BackupState(signedInAccount: _FakeGoogleAccount()).isSignedIn,
        isTrue,
      );
    });

    test('requiresDriveLogin عبر التوليفات الأربع', () {
      // بلا حساب وبلا تخطي → يلزم الدخول
      expect(BackupState().requiresDriveLogin, isTrue);
      // بلا حساب مع تخطي → لا يلزم
      expect(BackupState(driveLoginSkipped: true).requiresDriveLogin, isFalse);
      // بحساب → لا يلزم حتى لو كان علم التخطي مسجلاً
      expect(
        BackupState(
          signedInAccount: _FakeGoogleAccount(),
          driveLoginSkipped: false,
        ).requiresDriveLogin,
        isFalse,
      );
      expect(
        BackupState(
          signedInAccount: _FakeGoogleAccount(),
          driveLoginSkipped: true,
        ).requiresDriveLogin,
        isFalse,
      );
    });

    test('isWorking صحيح للحالات الست العاملة وخطأ لغيرها', () {
      const working = <BackupStatus>{
        BackupStatus.signIn,
        BackupStatus.uploading,
        BackupStatus.downloading,
        BackupStatus.restoring,
        BackupStatus.checkingPermissions,
        BackupStatus.importingFile,
      };
      const notWorking = <BackupStatus>{
        BackupStatus.idle,
        BackupStatus.success,
        BackupStatus.error,
      };

      for (final status in BackupStatus.values) {
        final state = BackupState(status: status);
        if (working.contains(status)) {
          expect(state.isWorking, isTrue, reason: '${status.name} يجب أن يعمل');
        } else {
          expect(notWorking, contains(status));
          expect(
            state.isWorking,
            isFalse,
            reason: '${status.name} ليس حالة عمل',
          );
        }
      }
    });

    test('التوليفة الكاملة: عملية جارية بحساب مُسجل — الحقول متسقة', () {
      final state = BackupState(
        status: BackupStatus.uploading,
        message: 'رفع النسخة الاحتياطية',
        progress: 0.5,
        signedInAccount: _FakeGoogleAccount(),
        databaseSizeBytes: 2048,
        hasStoragePermission: true,
        googleDriveSyncEnabled: true,
      );

      expect(state.isSignedIn, isTrue);
      expect(state.requiresDriveLogin, isFalse);
      expect(state.isWorking, isTrue);
      expect(state.status, isNot(BackupStatus.error));
      expect(state.progress, inInclusiveRange(0, 1));

      // عند الخطأ: لم تعد حالة عمل (تغطي مسار التقاط الاستثناء)
      final failed = state.copyWith(status: BackupStatus.error);
      expect(failed.isWorking, isFalse);
      expect(failed.isSignedIn, isTrue);
    });
  });
}
