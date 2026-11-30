import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/screen_sync_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ScreenSyncController Appwrite push', () {
    late ScreenSyncController controller;

    tearDown(() {
      controller.dispose();
    });

    test('pushes marked changes through the Appwrite sync operation', () async {
      var pushCalls = 0;
      controller = ScreenSyncController(
        screenId: 'booking_checkout',
        checkConnectivity: () async => [ConnectivityResult.wifi],
        pushToAppwrite: () async {
          pushCalls++;
          return true;
        },
      );

      controller.markChanged();
      final success = await controller.syncNow();

      expect(success, isTrue);
      expect(pushCalls, 1);
      expect(controller.hasChanges, isFalse);
    });

    test('keeps changes pending when the Appwrite push fails', () async {
      controller = ScreenSyncController(
        screenId: 'booking_checkout',
        checkConnectivity: () async => [ConnectivityResult.wifi],
        pushToAppwrite: () async => false,
      );

      controller.markChanged();
      final success = await controller.syncNow();

      expect(success, isFalse);
      expect(controller.hasChanges, isTrue);
    });
  });
}
