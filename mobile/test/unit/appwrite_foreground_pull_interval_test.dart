import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:marina_hotel_mobile/services/appwrite_sync_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Appwrite successful pull timestamp persistence', () {
    test(
      'stores and reads epoch milliseconds after preferences reload',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        final preferences = await SharedPreferences.getInstance();
        final completedAt = DateTime.utc(2026, 11, 29, 12, 34, 56, 789);

        expect(
          AppwriteSyncManager.readLastSuccessfulPullEpoch(preferences),
          isNull,
        );
        await AppwriteSyncManager.saveLastSuccessfulPullTime(
          preferences,
          completedAt,
        );

        await preferences.reload();
        final reloadedPreferences = await SharedPreferences.getInstance();
        expect(
          reloadedPreferences.getInt(
            AppwriteSyncManager.lastSuccessfulPullPreferenceKey,
          ),
          completedAt.millisecondsSinceEpoch,
        );
        expect(
          AppwriteSyncManager.readLastSuccessfulPullEpoch(reloadedPreferences),
          completedAt.millisecondsSinceEpoch,
        );
      },
    );
  });

  group('Appwrite foreground pull interval', () {
    final now = DateTime.utc(2026, 11, 29, 12);

    test('pulls when there is no recorded successful pull', () {
      expect(
        AppwriteSyncManager.isForegroundPullDue(
          lastSuccessfulPullEpoch: null,
          now: now,
        ),
        isTrue,
      );
    });

    test('does not pull before one hour has elapsed', () {
      final lastPull = now.subtract(const Duration(minutes: 59));
      expect(
        AppwriteSyncManager.isForegroundPullDue(
          lastSuccessfulPullEpoch: lastPull.millisecondsSinceEpoch,
          now: now,
        ),
        isFalse,
      );
    });

    test('pulls when exactly one hour has elapsed', () {
      final lastPull = now.subtract(const Duration(hours: 1));
      expect(
        AppwriteSyncManager.isForegroundPullDue(
          lastSuccessfulPullEpoch: lastPull.millisecondsSinceEpoch,
          now: now,
        ),
        isTrue,
      );
    });

    test('pulls when more than one hour has elapsed', () {
      final lastPull = now.subtract(const Duration(hours: 1, minutes: 1));
      expect(
        AppwriteSyncManager.isForegroundPullDue(
          lastSuccessfulPullEpoch: lastPull.millisecondsSinceEpoch,
          now: now,
        ),
        isTrue,
      );
    });

    test(
      'does not attempt when offline, busy, or Outbox has pending changes',
      () {
        expect(
          AppwriteSyncManager.canAttemptForegroundPull(
            isOnline: false,
            syncInProgress: false,
            undeliveredOutboxCount: 0,
          ),
          isFalse,
        );
        expect(
          AppwriteSyncManager.canAttemptForegroundPull(
            isOnline: true,
            syncInProgress: true,
            undeliveredOutboxCount: 0,
          ),
          isFalse,
        );
        expect(
          AppwriteSyncManager.canAttemptForegroundPull(
            isOnline: true,
            syncInProgress: false,
            undeliveredOutboxCount: 1,
          ),
          isFalse,
        );
        expect(
          AppwriteSyncManager.canAttemptForegroundPull(
            isOnline: true,
            syncInProgress: false,
            undeliveredOutboxCount: 0,
          ),
          isTrue,
        );
      },
    );

    test('pulls if the device clock moved behind the saved timestamp', () {
      final lastPull = now.add(const Duration(minutes: 1));
      expect(
        AppwriteSyncManager.isForegroundPullDue(
          lastSuccessfulPullEpoch: lastPull.millisecondsSinceEpoch,
          now: now,
        ),
        isTrue,
      );
    });
  });

  group('Appwrite last app-open timestamp persistence', () {
    test('stores and reads epoch milliseconds after preferences reload',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final preferences = await SharedPreferences.getInstance();
      final openedAt = DateTime.utc(2026, 12, 6, 8, 15, 30, 123);

      expect(
        AppwriteSyncManager.readLastAppOpenEpoch(preferences),
        isNull,
      );
      await AppwriteSyncManager.saveLastAppOpenTime(preferences, openedAt);

      await preferences.reload();
      final reloadedPreferences = await SharedPreferences.getInstance();
      expect(
        reloadedPreferences.getInt(
          AppwriteSyncManager.lastAppOpenPreferenceKey,
        ),
        openedAt.millisecondsSinceEpoch,
      );
      expect(
        AppwriteSyncManager.readLastAppOpenEpoch(reloadedPreferences),
        openedAt.millisecondsSinceEpoch,
      );
    });
  });

  group('Appwrite app-open pull trigger (auto delta sync on open)', () {
    final now = DateTime.utc(2026, 12, 6, 14);

    test('pulls on the first open after install or update', () {
      expect(
        AppwriteSyncManager.isAppOpenPullDue(lastAppOpenEpoch: null, now: now),
        isTrue,
      );
    });

    test('does not pull when the app was opened less than an hour ago', () {
      final lastOpen = now.subtract(const Duration(minutes: 59));
      expect(
        AppwriteSyncManager.isAppOpenPullDue(
          lastAppOpenEpoch: lastOpen.millisecondsSinceEpoch,
          now: now,
        ),
        isFalse,
      );
    });

    test('pulls when exactly one hour passed since the previous open', () {
      final lastOpen = now.subtract(const Duration(hours: 1));
      expect(
        AppwriteSyncManager.isAppOpenPullDue(
          lastAppOpenEpoch: lastOpen.millisecondsSinceEpoch,
          now: now,
        ),
        isTrue,
      );
    });

    test('pulls when more than one hour passed since the previous open', () {
      final lastOpen = now.subtract(const Duration(hours: 3, minutes: 12));
      expect(
        AppwriteSyncManager.isAppOpenPullDue(
          lastAppOpenEpoch: lastOpen.millisecondsSinceEpoch,
          now: now,
        ),
        isTrue,
      );
    });

    test('pulls if the device clock moved behind the saved open time', () {
      final lastOpen = now.add(const Duration(minutes: 5));
      expect(
        AppwriteSyncManager.isAppOpenPullDue(
          lastAppOpenEpoch: lastOpen.millisecondsSinceEpoch,
          now: now,
        ),
        isTrue,
      );
    });
  });

  group('Combined foreground pull decision', () {
    final now = DateTime.utc(2026, 12, 6, 14);

    test(
      'pulls on fresh open after one hour even when a background job pulled '
      'recently',
      () {
        // السيناريو المطلوب: آخر فتح قبل ساعة والنصف، وسحب خلفي ناجح قبل 10
        // دقائق — يجب أن يتم السحب التلقائي عند الفتح رغم ذلك.
        final lastOpen = now.subtract(const Duration(hours: 1, minutes: 30));
        final lastPull = now.subtract(const Duration(minutes: 10));
        expect(
          AppwriteSyncManager.isForegroundPullRequired(
            lastAppOpenEpoch: lastOpen.millisecondsSinceEpoch,
            lastSuccessfulPullEpoch: lastPull.millisecondsSinceEpoch,
            now: now,
          ),
          isTrue,
        );
      },
    );

    test('skips when opened recently and a successful pull is fresh', () {
      final lastOpen = now.subtract(const Duration(minutes: 5));
      final lastPull = now.subtract(const Duration(minutes: 10));
      expect(
        AppwriteSyncManager.isForegroundPullRequired(
          lastAppOpenEpoch: lastOpen.millisecondsSinceEpoch,
          lastSuccessfulPullEpoch: lastPull.millisecondsSinceEpoch,
          now: now,
        ),
        isFalse,
      );
    });

    test('pulls when opened recently but the last pull is stale', () {
      final lastOpen = now.subtract(const Duration(minutes: 5));
      final lastPull = now.subtract(const Duration(hours: 2));
      expect(
        AppwriteSyncManager.isForegroundPullRequired(
          lastAppOpenEpoch: lastOpen.millisecondsSinceEpoch,
          lastSuccessfulPullEpoch: lastPull.millisecondsSinceEpoch,
          now: now,
        ),
        isTrue,
      );
    });

    test('pulls on fresh open when no pull was ever recorded', () {
      final lastOpen = now.subtract(const Duration(hours: 2));
      expect(
        AppwriteSyncManager.isForegroundPullRequired(
          lastAppOpenEpoch: lastOpen.millisecondsSinceEpoch,
          lastSuccessfulPullEpoch: null,
          now: now,
        ),
        isTrue,
      );
    });

    test('pulls on the first open when no timestamps exist', () {
      expect(
        AppwriteSyncManager.isForegroundPullRequired(
          lastAppOpenEpoch: null,
          lastSuccessfulPullEpoch: null,
          now: now,
        ),
        isTrue,
      );
    });
  });
}
