// النسخ التلقائي: تغيير داخل الحد الأدنى يُؤجَّل لا يُسقَط،
// وفشل النسخة يُعاد بحدّ — آخر تغييرات لا تبقى بلا نسخة بصمت.
import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/auto_backup_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() async {
    AutoBackupManager.debugBackupCreatorOverride = null;
    AutoBackupManager.debugNowOverride = null;
    await AutoBackupManager.instance.dispose();
  });

  test('تغيير داخل الحد الأدنى يُنسخ عند انقضائه بلا تغيير لاحق', () {
    fakeAsync((async) {
      var now = DateTime(2026, 12, 27, 10);
      AutoBackupManager.debugNowOverride = () => now;
      var backups = 0;
      AutoBackupManager.debugBackupCreatorOverride = () async {
        backups++;
      };
      SharedPreferences.setMockInitialValues(<String, Object>{
        'auto_local_backup_enabled': true,
        // نسخة قبل دقيقتين: الحد الأدنى 10 دقائق لم ينقضِ.
        'last_auto_backup_timestamp': now
            .subtract(const Duration(minutes: 2))
            .millisecondsSinceEpoch,
      });

      unawaited(AutoBackupManager.instance.onDataChange('bookings', 'update'));
      async.elapse(const Duration(seconds: 61));
      async.flushMicrotasks();
      expect(backups, 0, reason: 'مؤجلة داخل الحد الأدنى');

      // بلا أي تغيير جديد: عند انقضاء الحد الأدنى تُنسخ.
      now = now.add(const Duration(minutes: 9));
      async.elapse(const Duration(minutes: 9));
      async.flushMicrotasks();
      expect(backups, 1);
    });
  });

  test('فشل النسخة يُعاد بعد التأخير وينجح', () {
    fakeAsync((async) {
      final now = DateTime(2026, 12, 27, 10);
      AutoBackupManager.debugNowOverride = () => now;
      var attempts = 0;
      AutoBackupManager.debugBackupCreatorOverride = () async {
        attempts++;
        if (attempts == 1) throw StateError('disk full');
      };
      SharedPreferences.setMockInitialValues(<String, Object>{
        'auto_local_backup_enabled': true,
        'last_auto_backup_timestamp': 0,
      });

      unawaited(AutoBackupManager.instance.onDataChange('payments', 'create'));
      async.elapse(const Duration(seconds: 61));
      async.flushMicrotasks();
      expect(attempts, 1);

      async.elapse(const Duration(minutes: 5, seconds: 1));
      async.flushMicrotasks();
      expect(attempts, 2, reason: 'إعادة محاولة بعد الفشل');
    });
  });

  test('السقف موحّد: 6 محاولات إجمالاً ثم وقوف وفشل مرئي', () {
    fakeAsync((async) {
      final now = DateTime(2026, 12, 27, 10);
      AutoBackupManager.debugNowOverride = () => now;
      var attempts = 0;
      AutoBackupManager.debugBackupCreatorOverride = () async {
        attempts++;
        throw StateError('disk full');
      };
      SharedPreferences.setMockInitialValues(<String, Object>{
        'auto_local_backup_enabled': true,
        'last_auto_backup_timestamp': 0,
      });

      unawaited(AutoBackupManager.instance.onDataChange('payments', 'create'));
      async.elapse(const Duration(seconds: 61));
      async.flushMicrotasks();
      // إعادات كل 5 دقائق حتى السقف ثم لا دوران.
      for (var i = 0; i < 10; i++) {
        async.elapse(const Duration(minutes: 5, seconds: 1));
        async.flushMicrotasks();
      }
      expect(attempts, AutoBackupManager.maxAttempts);
      expect(attempts, 6, reason: 'الأولى داخلة في السقف لا فوقه');
      expect(
        AutoBackupManager.instance.failureNotifier.value,
        contains('فشل النسخ الاحتياطي التلقائي'),
      );
      expect(
        AutoBackupManager.instance.failureNotifier.value,
        contains('6/6'),
      );
    });
  });

  test('المعلّق والفشل محفوظان: قتل التطبيق لا يضيّعهما', () {
    fakeAsync((async) {
      final now = DateTime(2026, 12, 27, 10);
      AutoBackupManager.debugNowOverride = () => now;
      var attempts = 0;
      AutoBackupManager.debugBackupCreatorOverride = () async {
        attempts++;
        if (attempts == 1) throw StateError('disk full');
      };
      SharedPreferences.setMockInitialValues(<String, Object>{
        'auto_local_backup_enabled': true,
        'last_auto_backup_timestamp': 0,
      });

      unawaited(AutoBackupManager.instance.onDataChange('bookings', 'update'));
      async.elapse(const Duration(seconds: 61));
      async.flushMicrotasks();
      expect(attempts, 1);
      expect(AutoBackupManager.instance.failureNotifier.value, isNotNull);

      // محاكاة قتل: dispose يمسح الذاكرة فقط، المحفوظ يبقى.
      unawaited(AutoBackupManager.instance.dispose());
      async.flushMicrotasks();
      expect(AutoBackupManager.instance.failureNotifier.value, isNull);

      // إقلاع جديد: initialize يحمّل الفشل المرئي ويستأنف المعلّق.
      unawaited(AutoBackupManager.instance.initialize());
      async.flushMicrotasks();
      expect(
        AutoBackupManager.instance.failureNotifier.value,
        contains('disk full'),
      );
      async.elapse(const Duration(seconds: 61));
      async.flushMicrotasks();
      expect(attempts, 2, reason: 'المعلّق استؤنف بعد القتل');
      expect(
        AutoBackupManager.instance.failureNotifier.value,
        isNull,
        reason: 'النجاح يمسح الفشل المرئي',
      );
    });
  });
}
