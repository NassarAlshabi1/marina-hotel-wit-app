import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/fcm_service.dart';

void main() {
  group('firebaseMessagingSupported', () {
    test('supports Android, iOS and macOS', () {
      expect(firebaseMessagingSupported(isAndroid: true), isTrue);
      expect(firebaseMessagingSupported(isIOS: true), isTrue);
      expect(firebaseMessagingSupported(isMacOS: true), isTrue);
    });

    test('skips desktop and web builds', () {
      expect(firebaseMessagingSupported(), isFalse);
      expect(
        firebaseMessagingSupported(isWeb: true, isAndroid: true),
        isFalse,
      );
    });
  });
}
