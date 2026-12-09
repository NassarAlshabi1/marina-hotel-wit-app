import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/unified_sync_orchestrator.dart';

void main() {
  group('Appwrite foreground sync cycle', () {
    test('pushes pending local changes before attempting the due pull', () async {
      final operations = <String>[];

      final success =
          await UnifiedSyncOrchestrator.runAppwriteForegroundCycle(
            pushLocalChanges: () async {
              operations.add('push');
              return 2;
            },
            pullOnForegroundIfDue: () async {
              operations.add('pull');
              return true;
            },
          );

      expect(success, isTrue);
      expect(operations, ['push', 'pull']);
    });

    test('does not start a pull if the Appwrite push failed', () async {
      var pullStarted = false;

      final success =
          await UnifiedSyncOrchestrator.runAppwriteForegroundCycle(
            pushLocalChanges: () async => -1,
            pullOnForegroundIfDue: () async {
              pullStarted = true;
              return true;
            },
          );

      expect(success, isFalse);
      expect(pullStarted, isFalse);
    });
  });
}
