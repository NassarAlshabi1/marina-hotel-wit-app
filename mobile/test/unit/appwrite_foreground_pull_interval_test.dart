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
}
