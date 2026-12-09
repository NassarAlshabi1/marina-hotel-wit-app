// اختبارات منطق المزامنة الصافي (lib/services/cloudflare_sync_manager.dart
// — الثوابت والدوال الساكنة) وسياسة منع السحب أثناء وجود Outbox
// (lib/services/sync/outbox_pull_policy.dart).
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:marina_hotel_mobile/services/cloudflare_sync_manager.dart';
import 'package:marina_hotel_mobile/services/sync/outbox_pull_policy.dart';

DateTime _h(Duration d) => DateTime(2026, 12, 7, 12, 0).add(d);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AppwriteSyncManager — آخر وقت سحب ناجح', () {
    test('القراءة قبل أي حفظ تعيد null', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      expect(AppwriteSyncManager.readLastSuccessfulPullEpoch(prefs), isNull);
    });

    test('الحفظ والقراءة يعيدان نفس الوقت بالملي ثانية', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final when = _h(const Duration(minutes: 30));
      await AppwriteSyncManager.saveLastSuccessfulPullTime(prefs, when);
      expect(
        AppwriteSyncManager.readLastSuccessfulPullEpoch(prefs),
        when.millisecondsSinceEpoch,
      );
      expect(
        AppwriteSyncManager.readLastSuccessfulPullEpoch(prefs),
        prefs.getInt(AppwriteSyncManager.lastSuccessfulPullPreferenceKey),
      );
    });

    test('السحب مستحق عندما لا يوجد سحب ناجح سابق', () {
      expect(
        AppwriteSyncManager.isForegroundPullDue(
          lastSuccessfulPullEpoch: null,
          now: _h(Duration.zero),
        ),
        isTrue,
      );
    });

    test('سحب ناجح قبل دقائق يجعل السحب غير مستحق', () {
      final now = _h(Duration.zero);
      expect(
        AppwriteSyncManager.isForegroundPullDue(
          lastSuccessfulPullEpoch: now
              .subtract(const Duration(minutes: 5))
              .millisecondsSinceEpoch,
          now: now,
        ),
        isFalse,
      );
    });

    test('سحب ناجح قبل أكثر من ساعة يجعل السحب مستحقاً', () {
      final now = _h(Duration.zero);
      expect(
        AppwriteSyncManager.isForegroundPullDue(
          lastSuccessfulPullEpoch: now
              .subtract(const Duration(hours: 1))
              .millisecondsSinceEpoch,
          now: now,
        ),
        isTrue,
      );
    });

    test('ساعة فاصلة بالضبط تجعل السحب مستحقاً (>=)', () {
      final now = _h(Duration.zero);
      final justUnder = now
          .subtract(const Duration(hours: 1))
          .add(const Duration(milliseconds: 1));
      expect(
        AppwriteSyncManager.isForegroundPullDue(
          lastSuccessfulPullEpoch: justUnder.millisecondsSinceEpoch,
          now: now,
        ),
        isFalse,
      );
    });

    test('وقت سحب في المستقبل (ساعة الجهاز رجعت) يجعل السحب مستحقاً', () {
      final now = _h(Duration.zero);
      expect(
        AppwriteSyncManager.isForegroundPullDue(
          lastSuccessfulPullEpoch: now
              .add(const Duration(hours: 2))
              .millisecondsSinceEpoch,
          now: now,
        ),
        isTrue,
      );
    });
  });

  group('AppwriteSyncManager — آخر فتح للتطبيق', () {
    test('الحفظ والقراءة عبر المفتاح المخصص', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final openedAt = _h(const Duration(minutes: 10));
      await AppwriteSyncManager.saveLastAppOpenTime(prefs, openedAt);
      expect(
        AppwriteSyncManager.readLastAppOpenEpoch(prefs),
        openedAt.millisecondsSinceEpoch,
      );
    });

    test('أول فتح على الإطلاق (null) يستوجب السحب', () {
      expect(
        AppwriteSyncManager.isAppOpenPullDue(
          lastAppOpenEpoch: null,
          now: _h(Duration.zero),
        ),
        isTrue,
      );
    });

    test('فتح قبل دقائق لا يستوجب سحباً عند الفتح', () {
      final now = _h(Duration.zero);
      expect(
        AppwriteSyncManager.isAppOpenPullDue(
          lastAppOpenEpoch: now
              .subtract(const Duration(minutes: 2))
              .millisecondsSinceEpoch,
          now: now,
        ),
        isFalse,
      );
    });

    test('فتح بعد بقاء التطبيق مغلقاً أكثر من ساعة يستوجب السحب', () {
      final now = _h(Duration.zero);
      expect(
        AppwriteSyncManager.isAppOpenPullDue(
          lastAppOpenEpoch: now
              .subtract(const Duration(hours: 3))
              .millisecondsSinceEpoch,
          now: now,
        ),
        isTrue,
      );
    });

    test('فتح في المستقبل (ساعة الجهاز رجعت) يستوجب السحب', () {
      final now = _h(Duration.zero);
      expect(
        AppwriteSyncManager.isAppOpenPullDue(
          lastAppOpenEpoch: now
              .add(const Duration(minutes: 30))
              .millisecondsSinceEpoch,
          now: now,
        ),
        isTrue,
      );
    });
  });

  group('AppwriteSyncManager — قرار السحب الموحد عند الفتح', () {
    test('التطبيق مغلق طويلاً → سحب حتى لو كان السحب الأخير حديثاً', () {
      final now = _h(Duration.zero);
      expect(
        AppwriteSyncManager.isForegroundPullRequired(
          lastAppOpenEpoch: now
              .subtract(const Duration(hours: 2))
              .millisecondsSinceEpoch,
          lastSuccessfulPullEpoch: now
              .subtract(const Duration(minutes: 5))
              .millisecondsSinceEpoch,
          now: now,
        ),
        isTrue,
      );
    });

    test('فتح حديث وسحب ناجح حديث → لا سحب', () {
      final now = _h(Duration.zero);
      expect(
        AppwriteSyncManager.isForegroundPullRequired(
          lastAppOpenEpoch: now
              .subtract(const Duration(minutes: 1))
              .millisecondsSinceEpoch,
          lastSuccessfulPullEpoch: now
              .subtract(const Duration(minutes: 3))
              .millisecondsSinceEpoch,
          now: now,
        ),
        isFalse,
      );
    });

    test('فتح حديث لكن السحب الأخير قديم → سحب', () {
      final now = _h(Duration.zero);
      expect(
        AppwriteSyncManager.isForegroundPullRequired(
          lastAppOpenEpoch: now
              .subtract(const Duration(minutes: 1))
              .millisecondsSinceEpoch,
          lastSuccessfulPullEpoch: now
              .subtract(const Duration(hours: 2))
              .millisecondsSinceEpoch,
          now: now,
        ),
        isTrue,
      );
    });

    test('لا فتح ولا سحب مسجلان → سحب', () {
      expect(
        AppwriteSyncManager.isForegroundPullRequired(
          lastAppOpenEpoch: null,
          lastSuccessfulPullEpoch: null,
          now: _h(Duration.zero),
        ),
        isTrue,
      );
    });
  });

  group('AppwriteSyncManager — حواجز محاولة السحب المحلية', () {
    test('الاتصال مطلوب', () {
      expect(
        AppwriteSyncManager.canAttemptForegroundPull(
          isOnline: false,
          syncInProgress: false,
          undeliveredOutboxCount: 0,
        ),
        isFalse,
      );
    });

    test('مزامنة جارية تمنع سحباً آخر', () {
      expect(
        AppwriteSyncManager.canAttemptForegroundPull(
          isOnline: true,
          syncInProgress: true,
          undeliveredOutboxCount: 0,
        ),
        isFalse,
      );
    });

    test('Outbox فارغ يسمح بالسحب', () {
      expect(
        AppwriteSyncManager.canAttemptForegroundPull(
          isOnline: true,
          syncInProgress: false,
          undeliveredOutboxCount: 0,
        ),
        isTrue,
      );
    });

    test('Outbox غير مُسلَّم يمنع السحب (offline-first)', () {
      for (final n in [1, 3, 17]) {
        expect(
          AppwriteSyncManager.canAttemptForegroundPull(
            isOnline: true,
            syncInProgress: false,
            undeliveredOutboxCount: n,
          ),
          isFalse,
          reason: 'عدد $n من عناصر Outbox يجب أن يمنع السحب',
        );
      }
    });
  });

  group('OutboxPullPolicy', () {
    test('canPull يسمح فقط بصفر عناصر غير مُسلَّمة', () {
      expect(OutboxPullPolicy.canPull(undeliveredOutboxCount: 0), isTrue);
      expect(OutboxPullPolicy.canPull(undeliveredOutboxCount: 1), isFalse);
    });

    test('blockedMessage يتضمن العدد بالعربية', () {
      final msg = OutboxPullPolicy.blockedMessage(undeliveredOutboxCount: 5);
      expect(msg, contains('5'));
      expect(msg, contains('معلّقاً'));
    });
  });
}
