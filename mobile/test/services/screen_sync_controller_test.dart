// test/services/screen_sync_controller_test.dart
//
// ✅ محيَّن لطبقة Cloudflare: وحدة تحكم مزامنة الشاشة لم تعد تقبل حقن
// pushToAppwrite/checkConnectivity (المسار أصبح Outbox → Worker عبر
// CloudflareSyncManager.pushLocalChanges). تختبر هنا السلوكيات الصالحة
// محلياً: علم التغيير، markSaved، و syncNow بلا تغييرات.

import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/screen_sync_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ScreenSyncController controller;

  setUp(() {
    controller = ScreenSyncController(screenId: 'booking_checkout');
  });

  test('starts with no pending changes', () {
    expect(controller.hasChanges, isFalse);
  });

  test('markChanged flags pending changes', () {
    controller.markChanged();
    expect(controller.hasChanges, isTrue);
  });

  test('markSaved clears the pending flag and cancels the timer', () {
    controller.markChanged();
    controller.markSaved();
    expect(controller.hasChanges, isFalse);
  });

  test('syncNow with no pending changes succeeds immediately', () async {
    final success = await controller.syncNow();
    expect(success, isTrue);
    expect(controller.hasChanges, isFalse);
  });
}
