import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/appwrite_sync_manager.dart';

void main() {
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
